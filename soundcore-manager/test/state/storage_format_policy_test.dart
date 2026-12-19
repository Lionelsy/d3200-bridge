// Storage-format policy: keep the raw `.opus` by default and only derive a
// `.wav` when the user asks for one.
//
//   * `autoGenerateWav` is off by default, so the realtime finalize path
//     registers the raw `.opus` and never calls the converter;
//   * turning it on restores the old behavior (the derived `.wav` wins the
//     one-row catalogue);
//   * the explicit `exportLocalAsWav` always converts (the flag never gates
//     it), keeps the `.opus` bytes untouched, and holds the existing
//     `_finalizingRecordings` lock so rename/delete stay fail-closed while the
//     conversion runs;
//   * an existing `.wav` + `.opus` pair keeps its catalogue preference and its
//     WAV-cleanup accounting while the flag is off.
//
// All bytes are synthetic fixtures (`opusPayload` / `wavForOpus` /
// `writeWavPair`); nothing here decodes real audio and no socket is opened.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    root = await installAppTestRoot('anker_storage_policy_');
  });

  setUp(() async {
    // Each case owns an empty export directory: the WAV accounting case counts
    // every `.wav` in it, and earlier cases deliberately leave derived files.
    if (await root.exportsDir.exists()) {
      await root.exportsDir.delete(recursive: true);
    }
    await root.exportsDir.create(recursive: true);
  });

  tearDownAll(() async {
    await removeAppTestRoot(root);
  });

  test('default policy: a realtime final keeps only the .opus', () async {
    var calls = 0;
    final c = RecorderController(
      loadPersistedState: false,
      wavConverter: (path) async {
        calls++;
        return path;
      },
    )..connected = true;
    addTearDown(c.dispose);
    const id = 1783920001;

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: id,
        path: root.exportPath(id),
        bytesReceived: 320,
        finalizeReason: 'done',
      ),
    );
    await pumpEventQueue();

    expect(c.autoGenerateWav, isFalse);
    expect(calls, 0, reason: 'the default policy must not start a conversion');
    expect(
      File(p.join(root.exportsDir.path, '$id.wav')).existsSync(),
      isFalse,
      reason: 'no derived WAV may appear while the flag is off',
    );
    expect(
      File(p.join(root.exportsDir.path, '$id.wav.part')).existsSync(),
      isFalse,
    );
    expect(c.localPathFor(id)!.endsWith('.opus'), isTrue);
    expect(
      c.statusMessage!.startsWith('实时录音已保存'),
      isTrue,
      reason: 'the saved-again message is not tied to a WAV conversion',
    );
    expect(
      c.canResetDevice,
      isTrue,
      reason: 'the finalize lock must be released even without a conversion',
    );
  });

  test('with the policy on, a realtime final still derives the WAV', () async {
    var calls = 0;
    final c = RecorderController(
      loadPersistedState: false,
      wavConverter: (path) async {
        calls++;
        final wav = '${path.substring(0, path.length - '.opus'.length)}.wav';
        // Write a real 40 ms WAV (2 × 20 ms frames) so the catalogue and the
        // exact-copy check see a parseable header, not a stub.
        File(wav).writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
        return wav;
      },
    )
      ..autoGenerateWav = true
      ..connected = true;
    addTearDown(c.dispose);
    const id = 1783920002;

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: id,
        path: root.exportPath(id),
        bytesReceived: 320,
        finalizeReason: 'done',
      ),
    );
    await pumpEventQueue();

    final wav = p.join(root.exportsDir.path, '$id.wav');
    expect(calls, 1);
    expect(File(wav).existsSync(), isTrue);
    expect(c.exportedPaths.contains(wav), isTrue);
    expect(c.localPathFor(id), wav);
  });

  test(
    'explicit export writes the WAV, wins the catalogue, keeps .opus bytes',
    () async {
      const id = 1783920003;
      final c = RecorderController(
        loadPersistedState: false,
        wavConverter: (path) async {
          final wav = '${path.substring(0, path.length - '.opus'.length)}.wav';
          File(wav).writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
          return wav;
        },
      );
      addTearDown(c.dispose);
      // 2 frames = 40 list units = 320 payload bytes = 40 ms.
      c.files = [
        OfflineFileEntry(
          fileId: id,
          sizeBytes: 2 * OfflineFileEntry.listUnitsPerFrame,
        ),
      ];
      final opusPath = root.exportPath(id);
      File(opusPath).writeAsBytesSync(opusPayload(2));

      final produced = await c.exportLocalAsWav(opusPath);

      expect(produced, p.join(root.exportsDir.path, '$id.wav'));
      expect(File(produced).existsSync(), isTrue);
      expect(c.localPathFor(id), produced);
      expect(
        c.hasLocalExportCopyFresh(id),
        isTrue,
        reason: 'the raw .opus is the exact 320 B copy of the 40 ms entry',
      );
      expect(File(opusPath).readAsBytesSync(), opusPayload(2));

      // Exporting twice is allowed; `_wavConversions` is dropped in `finally`,
      // so only the resulting path and the untouched .opus are pinned here.
      final again = await c.exportLocalAsWav(opusPath);
      expect(again, produced);
      expect(File(opusPath).readAsBytesSync(), opusPayload(2));
    },
  );

  test('explicit export refuses .opus.bin, .wav and a missing .opus', () async {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    const binId = 1783920011;
    const wavId = 1783920012;
    const missingId = 1783920013;
    final binPath = p.join(root.exportsDir.path, '$binId.opus.bin');
    File(binPath).writeAsBytesSync(List<int>.filled(160, 7));
    final wavInput = File(p.join(root.exportsDir.path, '$wavId.wav'))
      ..writeAsBytesSync(wavForOpus(opusFrameBytes));
    final wavBytes = wavInput.readAsBytesSync();

    await expectLater(
      c.exportLocalAsWav(binPath),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('无法导出 WAV'),
        ),
      ),
      reason: 'ciphertext is not a raw .opus',
    );
    await expectLater(
      c.exportLocalAsWav(wavInput.path),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('无法导出 WAV'),
        ),
      ),
      reason: 'an existing .wav already is the requested format',
    );
    await expectLater(
      c.exportLocalAsWav(p.join(root.exportsDir.path, '$missingId.opus')),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('文件不存在'),
        ),
      ),
      reason: 'a missing source must fail before any conversion',
    );

    expect(File(p.join(root.exportsDir.path, '$binId.wav')).existsSync(), isFalse);
    expect(
      File(p.join(root.exportsDir.path, '$binId.wav.part')).existsSync(),
      isFalse,
    );
    expect(
      File(p.join(root.exportsDir.path, '$missingId.wav')).existsSync(),
      isFalse,
    );
    expect(
      File(p.join(root.exportsDir.path, '$missingId.wav.part')).existsSync(),
      isFalse,
    );
    // The .wav input is the fixture itself: only its bytes are pinned.
    expect(wavInput.readAsBytesSync(), wavBytes);
  });

  test('while the export runs, rename and delete are refused', () async {
    const id = 1783920021;
    final gate = Completer<void>();
    var calls = 0;
    final c = RecorderController(
      loadPersistedState: false,
      wavConverter: (path) async {
        calls++;
        await gate.future;
        final wav = '${path.substring(0, path.length - '.opus'.length)}.wav';
        File(wav).writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
        return wav;
      },
    );
    addTearDown(c.dispose);
    final opusPath = root.exportPath(id);
    File(opusPath).writeAsBytesSync(opusPayload(2));

    final future = c.exportLocalAsWav(opusPath);
    await pumpEventQueue();

    await expectLater(
      c.renameLocalExport(opusPath, '改名'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('录音保存后再试'),
        ),
      ),
    );
    final del = await c.deleteLocalExports([opusPath]);
    expect(del.deleted, 0);
    expect(del.failed.single, contains('录音保存后再删除'));

    gate.complete();
    final produced = await future;
    expect(calls, 1);
    expect(File(produced).existsSync(), isTrue);

    // The lock is gone once the export settled: the ordinary path works again.
    final renamed = await c.renameLocalExport(produced, '改名');
    expect(File(renamed).existsSync(), isTrue);
  });

  test('the default policy keeps existing WAV rows and cleanup accounting', () async {
    const id = 1783920031;
    writeWavPair(root.exportsDir, id, frames: 2);
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    c.files = [
      OfflineFileEntry(
        fileId: id,
        sizeBytes: 2 * OfflineFileEntry.listUnitsPerFrame,
      ),
    ];

    await c.refreshLocalFiles();
    // `refreshLocalFiles` only rescans the directory; the WAV breakdown is
    // filled by the storage-usage refresh (with its own 10 s window).
    await c.refreshLocalStorageUsage();

    expect(c.autoGenerateWav, isFalse);
    expect(
      c.localPathFor(id)!.endsWith('.wav'),
      isTrue,
      reason: 'the catalogue still prefers an existing WAV over its .opus',
    );
    expect(c.storageSummary.wav.count, 1);
    expect(c.storageSummary.wav.hasReclaimable, isTrue);
  });
}
