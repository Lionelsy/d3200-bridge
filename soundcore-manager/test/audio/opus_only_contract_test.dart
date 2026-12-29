// Contract tests for the "only .opus" local export world.
//
// A device recording is stored as a bare `.opus` frame stream. The app must
// treat a byte-exact `.opus` as a complete local recording: playback and
// sharing mux it to `.ogg` on demand, duration comes from the frame count,
// device-delete claims and Wi-Fi exports use exact payload bytes, and merely
// loading the catalogue must not pre-generate a `.wav`.
//
// Every test here starts from an `.opus`-only directory. Where a conversion
// could otherwise hide the raw-file contract, the WAV converter is injected
// (and made to fail / produce a deliberately wrong WAV) so the outcome does
// not depend on whether the host has libopus.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/audio_duration.dart';
import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('opus_only_contract_');
    _exports = _root.exportsDir;
    AppSettingsStore.debugFileOverride = File(
      p.join(_root.root.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    if (await _exports.exists()) await _exports.delete(recursive: true);
    await _exports.create(recursive: true);
    final share = _root.shareDir;
    if (await share.exists()) await share.delete(recursive: true);
    final scratch = _scratchDir();
    if (await scratch.exists()) await scratch.delete(recursive: true);
    await scratch.create(recursive: true);
  });

  // ① ── playback / ensurePlayable ────────────────────────────────────────
  group('playback (only .opus)', () {
    test('a raw .opus becomes a structurally exact .ogg and no .wav', () async {
      final dir = _scratchDir();
      final id = _nextId();
      final source = _writeRaw(dir, id, frames: 3);
      final raw = source.readAsBytesSync();

      final playable = await OggOpus.ensurePlayable(source.path);

      expect(playable, p.join(dir.path, '$id.ogg'));
      final bytes = File(playable).readAsBytesSync();
      expect(OggOpus.isOgg(bytes), isTrue);
      expect(
        bytes,
        equals(OggOpus.muxRawFrames(raw)),
        reason: 'the sidecar must be the canonical mux of the .opus frames',
      );
      expect(_names(dir), ['$id.ogg', '$id.opus']);
      expect(
        File(p.join(dir.path, '$id.wav')).existsSync(),
        isFalse,
        reason: 'playback never requires a WAV derivative',
      );
    });

    test(
      'incomplete sidecars are rebuilt, never reused on size+mtime alone',
      () async {
        final dir = _scratchDir();
        final id = _nextId();
        final source = _writeRaw(dir, id, frames: 2);
        final expected = OggOpus.muxRawFrames(source.readAsBytesSync());
        final sidecar = File(p.join(dir.path, '$id.ogg'));
        final sourceModified = DateTime(2026, 1, 1, 12);
        source.setLastModifiedSync(sourceModified);
        final newer = sourceModified.add(const Duration(minutes: 1));

        // A newer 65-B blob used to be trusted as a playable cache. Only a
        // structurally complete Ogg may be reused now.
        sidecar.writeAsBytesSync(Uint8List(65)..fillRange(0, 65, 0xCC));
        sidecar.setLastModifiedSync(newer);
        await OggOpus.ensurePlayable(source.path);
        expect(sidecar.readAsBytesSync(), equals(expected));

        // A real Ogg whose final page was truncated must also be rebuilt: a
        // valid OpusHead is not enough to prove the file is complete.
        final truncated = Uint8List.sublistView(
          expected,
          0,
          expected.length - 7,
        );
        sidecar.writeAsBytesSync(truncated);
        sidecar.setLastModifiedSync(newer.add(const Duration(minutes: 1)));
        await OggOpus.ensurePlayable(source.path);
        expect(sidecar.readAsBytesSync(), equals(expected));
        expect(_names(dir), ['$id.ogg', '$id.opus']);
      },
    );

    test('encrypted .opus.bin is refused by both playback seams', () async {
      final dir = _scratchDir();
      final id = _nextId();
      final bin = File(p.join(dir.path, '$id.opus.bin'))
        ..writeAsBytesSync(opusPayload(2));

      await expectLater(
        OggOpus.ensurePlayable(bin.path),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            '加密未解密，不可播放',
          ),
        ),
      );
      expect(File(p.join(dir.path, '$id.opus.bin.ogg')).existsSync(), isFalse);
      expect(_names(dir), ['$id.opus.bin']);

      final controller = _controller();
      await controller.playExported(bin.path, fileId: id);

      expect(controller.errorMessage, '加密未解密，不可播放');
      expect(controller.statusMessage, '无法播放');
      expect(controller.playingPath, isNull);
      expect(File(p.join(dir.path, '$id.opus.bin.ogg')).existsSync(), isFalse);
    });
  });

  // ② ── share / save through writePlayableTo ─────────────────────────────
  group('share / save (only .opus)', () {
    test('writePlayableTo muxes raw frames into the requested .ogg', () async {
      final dir = _scratchDir();
      final id = _nextId();
      final source = _writeRaw(dir, id, frames: 3);
      final target = File(p.join(dir.path, 'shared', '$id.ogg'));
      await target.parent.create(recursive: true);

      await OggOpus.writePlayableTo(source.path, target.path);

      expect(OggOpus.isOgg(target.readAsBytesSync()), isTrue);
      expect(
        target.readAsBytesSync(),
        equals(OggOpus.muxRawFrames(source.readAsBytesSync())),
      );
      expect(_names(target.parent), ['$id.ogg']);
      expect(
        File(p.join(dir.path, '$id.wav')).existsSync(),
        isFalse,
        reason: 'saving never invents a WAV beside the source',
      );
    });

    test('writePlayableTo refuses .opus.bin and writes nothing', () async {
      final dir = _scratchDir();
      final id = _nextId();
      final bin = File(p.join(dir.path, '$id.opus.bin'))
        ..writeAsBytesSync(opusPayload(2));
      final target = File(p.join(dir.path, 'shared', '$id.ogg'));
      await target.parent.create(recursive: true);

      await expectLater(
        OggOpus.writePlayableTo(bin.path, target.path),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            '加密文件无法导出',
          ),
        ),
      );
      expect(_names(target.parent), isEmpty);
    });

    test('saveLocalCopies muxes the only .opus and writes no .wav', () async {
      final id = _nextId();
      final source = _writeRaw(_exports, id, frames: 3, label: '周会');
      final controller = _controller();
      final destination = Directory(p.join(_root.root.path, 'save_$id'));
      addTearDown(() {
        if (destination.existsSync()) destination.deleteSync(recursive: true);
      });

      final result = await controller.saveLocalCopies([
        source.path,
      ], destination.path);

      expect(result.audios, 1);
      expect(result.transcripts, 0);
      expect(result.failed, isEmpty);
      expect(_names(destination), ['${id}_周会.ogg']);
      final ogg = File(p.join(destination.path, '${id}_周会.ogg'));
      expect(OggOpus.isOgg(ogg.readAsBytesSync()), isTrue);
      expect(
        ogg.readAsBytesSync(),
        equals(OggOpus.muxRawFrames(source.readAsBytesSync())),
      );
      expect(
        File(p.join(destination.path, '${id}_周会.wav')).existsSync(),
        isFalse,
      );
    });

    test('prepareLocalSharePaths returns only the muxed .ogg', () async {
      final id = _nextId();
      final source = _writeRaw(_exports, id, frames: 2);
      final controller = _controller();

      final paths = await controller.prepareLocalSharePaths([source.path]);

      final oggPath = p.join(_root.shareDir.path, '$id.ogg');
      expect(paths, [oggPath]);
      expect(_names(_root.shareDir), ['$id.ogg']);
      expect(OggOpus.isOgg(File(oggPath).readAsBytesSync()), isTrue);
      expect(
        File(oggPath).readAsBytesSync(),
        equals(OggOpus.muxRawFrames(source.readAsBytesSync())),
      );
      expect(
        File(p.join(_root.shareDir.path, '$id.wav')).existsSync(),
        isFalse,
      );
    });
  });

  // ③ ── AudioDuration ───────────────────────────────────────────────────
  group('duration (only .opus)', () {
    test('frame count gives the duration; .opus.bin has none', () async {
      final dir = _scratchDir();
      final id = _nextId();
      final exact = _writeRaw(dir, id, frames: 3);
      expect(
        await AudioDuration.read(exact.path),
        const Duration(milliseconds: 60),
      );

      // A trailing partial frame still counts as one 20 ms frame.
      final partial = File(p.join(dir.path, '${id}_partial.opus'))
        ..writeAsBytesSync(Uint8List(161)..fillRange(0, 161, 0x55));
      expect(
        await AudioDuration.read(partial.path),
        const Duration(milliseconds: 40),
      );

      final bin = File(p.join(dir.path, '$id.opus.bin'))
        ..writeAsBytesSync(opusPayload(3));
      expect(
        await AudioDuration.read(bin.path),
        isNull,
        reason:
            'ciphertext must never present a plausible frame-count duration',
      );
    });

    test('localDurationForPath never invents a duration for .opus.bin', () {
      final controller = _controller();
      final bin = File(p.join(_exports.path, '${_nextId()}.opus.bin'))
        ..writeAsBytesSync(opusPayload(2));

      expect(controller.localDurationForPath(bin.path), isNull);
    });
  });

  // ④ ── exact local-copy completeness ───────────────────────────────────
  group('exact local-copy completeness (only .opus)', () {
    test('only a byte-exact .opus counts', () async {
      final controller = _controller();
      final id = _nextId();
      final entry = _entry(id, frames: 3); // 480 B of payload
      controller.files = [entry];

      final exact = _writeRaw(_exports, id, frames: 3, label: 'Exact');
      controller.localPathsByFileId[id] = exact.path;
      expect(controller.hasLocalExportCopy(id), isTrue);
      expect(controller.hasLocalExportCopyFresh(id), isTrue);
      expect(await controller.hasCompleteLocalExportCopy(id), isTrue);
      expect(controller.unexportedFiles, isEmpty);

      for (final length in [entry.payloadBytes - 1, entry.payloadBytes + 1]) {
        final path = _writeRaw(
          _exports,
          id,
          label: 'Len$length',
          byteLength: length,
        );
        controller.localPathsByFileId[id] = path.path;

        expect(controller.hasLocalExportCopy(id), isFalse, reason: '$length B');
        expect(
          controller.hasLocalExportCopyFresh(id),
          isFalse,
          reason: '$length B',
        );
        expect(
          await controller.hasCompleteLocalExportCopy(id),
          isFalse,
          reason: '$length B',
        );
        expect(
          controller.unexportedFiles.map((file) => file.fileId),
          contains(id),
        );
      }
    });

    test('a length-equal .opus.bin or .ogg is never a copy', () async {
      final controller = _controller();
      final id = _nextId();
      final entry = _entry(id, frames: 3);
      controller.files = [entry];

      final bin = File(p.join(_exports.path, '${id}_Raw.opus.bin'))
        ..writeAsBytesSync(List<int>.filled(entry.payloadBytes, 0xAB));
      controller.localPathsByFileId[id] = bin.path;
      expect(controller.hasLocalExportCopy(id), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(id), isFalse);

      final ogg = File(p.join(_exports.path, '${id}_Sidecar.ogg'))
        ..writeAsBytesSync(List<int>.filled(entry.payloadBytes, 0xAB));
      controller.localPathsByFileId[id] = ogg.path;
      expect(controller.hasLocalExportCopy(id), isFalse);
      expect(await controller.hasCompleteLocalExportCopy(id), isFalse);
      expect(
        controller.unexportedFiles.map((file) => file.fileId),
        contains(id),
      );
    });
  });

  // ⑤ ── auto-delete claim completion ────────────────────────────────────
  group('auto-delete claim (only .opus)', () {
    test(
      'a byte-exact .opus completes the claim and queues one delete',
      () async {
        final ble = _RecordingBle();
        addTearDown(ble.dispose);
        final controller = _claimController(ble);
        final id = _nextId();
        final entry = _entry(id, frames: 3);
        final path = _writeRaw(_exports, id, frames: 3);
        controller.files = [entry];
        controller.localPathsByFileId[id] = path.path;
        controller.seedOfflineDeleteClaimForTesting(
          fileId: id,
          opusPath: path.path,
          manifestBytes: entry.payloadBytes,
        );

        await controller.completeOfflineDeleteClaimsForTesting({id});

        expect(controller.offlineDeleteClaimCount, 0);
        expect(controller.pendingDeviceDeleteCount, 1);
        expect(controller.pendingDeviceDeleteIds, [id]);
        expect(
          ble.writes,
          isEmpty,
          reason: 'the deliberately long flush delay is not reached here',
        );
      },
    );

    test('a short .opus keeps the claim and queues nothing', () async {
      final ble = _RecordingBle();
      addTearDown(ble.dispose);
      final controller = _claimController(ble);
      final id = _nextId();
      final entry = _entry(id, frames: 3);
      final path = _writeRaw(
        _exports,
        id,
        byteLength: entry.payloadBytes - opusFrameBytes,
      );
      controller.files = [entry];
      controller.localPathsByFileId[id] = path.path;
      controller.seedOfflineDeleteClaimForTesting(
        fileId: id,
        opusPath: path.path,
        manifestBytes: entry.payloadBytes,
      );

      await controller.completeOfflineDeleteClaimsForTesting({id});

      expect(controller.offlineDeleteClaimCount, 1);
      expect(controller.pendingDeviceDeleteCount, 0);
      expect(ble.writes, isEmpty);
    });

    test('a byte-equal .opus.bin never proves the claim', () async {
      final ble = _RecordingBle();
      addTearDown(ble.dispose);
      final controller = _claimController(ble);
      final id = _nextId();
      final entry = _entry(id, frames: 3);
      final bin = File(p.join(_exports.path, '$id.opus.bin'))
        ..writeAsBytesSync(List<int>.filled(entry.payloadBytes, 0xAB));
      controller.files = [entry];
      controller.localPathsByFileId[id] = bin.path;
      controller.seedOfflineDeleteClaimForTesting(
        fileId: id,
        opusPath: bin.path,
        manifestBytes: entry.payloadBytes,
      );

      await controller.completeOfflineDeleteClaimsForTesting({id});

      expect(controller.offlineDeleteClaimCount, 1);
      expect(controller.pendingDeviceDeleteCount, 0);
      expect(ble.writes, isEmpty);
    });
  });

  // ⑥ ── Wi-Fi export exact-raw gate ─────────────────────────────────────
  group('Wi-Fi export (only .opus)', () {
    late _FakeWifi wifi;

    setUp(() {
      wifi = _FakeWifi();
    });

    tearDown(() async {
      await wifi.close();
    });

    Future<List<String>> runExport(
      RecorderController controller, {
      required String rawPath,
      required int id,
      required int frames,
    }) async {
      controller.files = [_entry(id, frames: frames)];
      wifi.rawPaths = [rawPath];
      final endpoint = await controller.beginWifiExport();
      expect(endpoint, isNotNull);
      await pumpEventQueue();
      return controller.continueWifiExport();
    }

    test('an exact .opus is saved even when its optional WAV fails', () async {
      final id = _nextId();
      final raw = _writeRaw(_exports, id, frames: 1);
      var converterCalls = 0;
      final controller = _wifiController(
        wifi,
        wavConverter: (_) async {
          converterCalls++;
          throw StateError('no WAV on this host');
        },
      );

      final paths = await runExport(
        controller,
        rawPath: raw.path,
        id: id,
        frames: 1,
      );

      expect(converterCalls, 1);
      expect(paths, [raw.path]);
      expect(controller.wifiExportSavedPaths, [raw.path]);
      expect(controller.wifiExportRejectedPaths, ['$id.opus']);
      expect(controller.errorMessage, 'WAV 转码失败，请重新导出。');
      expect(controller.localPathFor(id), raw.path);
      expect(File(p.join(_exports.path, '$id.wav')).existsSync(), isFalse);
    });

    test(
      'a wrong-duration WAV is deleted and the exact .opus is kept',
      () async {
        final id = _nextId();
        final raw = _writeRaw(_exports, id, frames: 1);
        var converterCalls = 0;
        final controller = _wifiController(
          wifi,
          wavConverter: (path) async {
            converterCalls++;
            final wav = File(
              '${path.substring(0, path.length - '.opus'.length)}.wav',
            );
            // 40 ms against a 20 ms manifest: a plausible but wrong derivative.
            await wav.writeAsBytes(wavForOpus(2 * opusFrameBytes));
            return wav.path;
          },
        );

        final paths = await runExport(
          controller,
          rawPath: raw.path,
          id: id,
          frames: 1,
        );

        expect(converterCalls, 1);
        expect(paths, [raw.path]);
        expect(controller.wifiExportSavedPaths, [raw.path]);
        expect(controller.wifiExportRejectedPaths, ['$id.opus']);
        expect(controller.errorMessage, 'WAV 转码失败，请重新导出。');
        expect(controller.localPathFor(id), raw.path);
        expect(
          File(p.join(_exports.path, '$id.wav')).existsSync(),
          isFalse,
          reason: 'an unverifiable WAV must not outrank the exact raw .opus',
        );
      },
    );

    test('a truncated .opus is rejected before any WAV conversion', () async {
      final id = _nextId();
      final raw = _writeRaw(_exports, id, byteLength: opusFrameBytes - 1);
      var converterCalls = 0;
      final controller = _wifiController(
        wifi,
        wavConverter: (path) async {
          converterCalls++;
          final wav = File(
            '${path.substring(0, path.length - '.opus'.length)}.wav',
          );
          await wav.writeAsBytes(wavForOpus(opusFrameBytes));
          return wav.path;
        },
      );

      final paths = await runExport(
        controller,
        rawPath: raw.path,
        id: id,
        frames: 1,
      );

      expect(converterCalls, 0);
      expect(paths, isEmpty);
      expect(controller.wifiExportSavedPaths, isEmpty);
      expect(controller.wifiExportRejectedPaths, ['$id.opus']);
      expect(controller.errorMessage, '未通过完整性校验，请重新导出。');
      expect(controller.exportProgress.phase, ExportPhase.error);
      expect(
        File(p.join(_exports.path, '$id.wav')).existsSync(),
        isFalse,
        reason: 'a WAV duration must not hide a truncated .opus',
      );
    });

    test('a byte-equal .opus.bin is rejected before any conversion', () async {
      final id = _nextId();
      final bin = File(p.join(_exports.path, '$id.opus.bin'))
        ..writeAsBytesSync(List<int>.filled(opusFrameBytes, 0xAB));
      var converterCalls = 0;
      final controller = _wifiController(
        wifi,
        wavConverter: (_) async {
          converterCalls++;
          throw StateError('must not run');
        },
      );

      final paths = await runExport(
        controller,
        rawPath: bin.path,
        id: id,
        frames: 1,
      );

      expect(converterCalls, 0);
      expect(paths, isEmpty);
      expect(controller.wifiExportSavedPaths, isEmpty);
      expect(controller.wifiExportRejectedPaths, ['$id.opus.bin']);
      expect(controller.errorMessage, '文件未能保存到本机，请重新导出。');
      expect(controller.exportProgress.error, '文件未能保存到本机，请重新导出。');
      expect(
        controller.wifiExportFileOutcomes.single.status,
        WifiExportFileStatus.missingOrUnusable,
      );
      expect(controller.exportProgress.phase, ExportPhase.error);
      expect(File(p.join(_exports.path, '$id.wav')).existsSync(), isFalse);
    });
  });

  // ⑦ ── catalogue preference mapping ────────────────────────────────────
  group('catalogue preference (only .opus)', () {
    test('a lone .opus stays; .opus beats .opus.bin; WAV stays preferred', () {
      expect(ExportCatalog.newestPathsFirst(['/exports/1700000001.opus']), [
        '/exports/1700000001.opus',
      ]);
      expect(
        ExportCatalog.newestPathsFirst([
          '/exports/1700000001.opus.bin',
          '/exports/1700000001.opus',
        ]),
        ['/exports/1700000001.opus'],
      );
      expect(
        ExportCatalog.newestPathsFirst([
          '/exports/1700000001.opus',
          '/exports/1700000001.wav',
        ]),
        ['/exports/1700000001.wav'],
      );
    });

    test('the generated .ogg sidecar is not a catalogue row', () {
      expect(
        ExportCatalog.isSupportedExportPath('/exports/1700000001.ogg'),
        isFalse,
      );
      expect(
        ExportCatalog.isSupportedExportPath('/exports/1700000001.opus.bin'),
        isTrue,
        reason: '.opus.bin remains reachable for explicit delete/diagnosis',
      );
      expect(
        ExportCatalog.isEncryptedRawPath('/exports/1700000001.opus.bin'),
        isTrue,
      );
      expect(
        ExportCatalog.isEncryptedRawPath('/exports/1700000001.opus'),
        isFalse,
      );
    });
  });

  // ⑧ ── catalogue load must not pre-generate WAV ────────────────────────
  group('catalogue load (only .opus)', () {
    test('loading a catalogue with one .opus creates no .wav', () async {
      final id = _nextId();
      final opus = _writeRaw(_exports, id, frames: 3);
      var converterCalls = 0;
      final controller = _controller(
        wavConverter: (_) async {
          converterCalls++;
          throw StateError('catalogue load must not convert');
        },
      );

      await controller.refreshLocalFiles();
      // The old implementation started an unawaited conversion. Give any
      // scheduled work a chance to run so its call count/WAV would be visible.
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(controller.localLibraryLoaded, isTrue);
      expect(controller.localLibraryLoadFailed, isFalse);
      expect(controller.exportedPaths, [opus.path]);
      expect(controller.localPathFor(id), opus.path);
      expect(converterCalls, 0);
      expect(
        File(p.join(_exports.path, '$id.wav')).existsSync(),
        isFalse,
        reason: 'WAV is an optional explicit conversion, not a catalogue step',
      );
      expect(_names(_exports), ['$id.opus']);

      // Duration still comes from the raw frame count, without any WAV.
      controller.localDurationForPath(opus.path);
      await _untilAsync(
        () => controller.localDurationForPath(opus.path) != null,
        reason: 'the raw .opus duration is loaded',
      );
      expect(
        controller.localDurationForPath(opus.path),
        const Duration(milliseconds: 60),
      );
    });
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

Directory _scratchDir() => Directory(p.join(_root.root.path, 'scratch'));

List<String> _names(Directory dir) {
  if (!dir.existsSync()) return const [];
  return dir
      .listSync(followLinks: false)
      .whereType<File>()
      .map((file) => p.basename(file.path))
      .toList()
    ..sort();
}

var _idCounter = 0;

int _nextId() => 1800000000 + _idCounter++;

OfflineFileEntry _entry(int id, {required int frames}) => OfflineFileEntry(
  fileId: id,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

File _writeRaw(
  Directory dir,
  int id, {
  int frames = 1,
  String? label,
  int? byteLength,
}) {
  final name = label == null ? '$id.opus' : '${id}_$label.opus';
  final file = File(p.join(dir.path, name));
  if (byteLength == null) {
    file.writeAsBytesSync(opusPayload(frames));
  } else {
    file.writeAsBytesSync(
      Uint8List(byteLength)..fillRange(0, byteLength, 0x55),
    );
  }
  return file;
}

Future<void> _untilAsync(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

RecorderController _controller({
  FakeBleServiceBase? ble,
  WifiExportService? wifi,
  Future<String> Function(String path)? wavConverter,
  Future<OpusSampleVerdict> Function(String path)? opusProbe,
  Duration deviceDeleteFlushDelay = const Duration(milliseconds: 20),
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi: wifi,
    wavConverter: wavConverter,
    opusSampleProbe: opusProbe,
    deviceDeleteFlushDelay: deviceDeleteFlushDelay,
  );
  addTearDown(controller.dispose);
  return controller;
}

RecorderController _claimController(_RecordingBle ble) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    // The host test runner has no libopus; the claim used here is about the
    // byte-exact file, not decoding, so keep the probe deterministic.
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    deviceDeleteFlushDelay: const Duration(seconds: 5),
  );
  addTearDown(controller.dispose);
  return controller;
}

RecorderController _wifiController(
  _FakeWifi wifi, {
  required Future<String> Function(String path) wavConverter,
}) {
  final ble = _SilentBle();
  addTearDown(ble.dispose);
  final controller = _controller(
    ble: ble,
    wifi: wifi,
    wavConverter: wavConverter,
  );
  controller
    ..connected = true
    ..encryptReady = true
    // The two Wi-Fi cases below pin the conversion-failure copy, so this
    // helper opts into automatic WAV generation explicitly.
    ..autoGenerateWav = true;
  return controller;
}

class _SilentBle extends FakeBleServiceBase {
  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

class _RecordingBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.of(frame));
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

class _FakeWifi extends WifiExportService {
  _FakeWifi()
    : super(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
      );

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  final _progress = StreamController<ExportProgress>.broadcast();

  List<String> rawPaths = const [];

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    _progress.add(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '设备热点启动中…',
        ssid: endpoint.ssid,
        password: endpoint.password,
        endpoint: endpoint,
      ),
    );
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) async => rawPaths;

  Future<void> close() => _progress.close();
}
