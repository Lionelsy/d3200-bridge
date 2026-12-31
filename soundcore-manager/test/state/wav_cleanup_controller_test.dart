// Controller-level contract for "clean up WAV copies" (storage cleanup).
//
// These tests drive the real RecorderController against an isolated app root:
//
//   1. the read-only dry-run reports WAV inventory + reclaimable bytes;
//   2. a confirmed cleanup deletes only the WAV halves and keeps the Opus,
//      transcript, speaker aliases, duration, metadata and translation;
//   3. WAV-only, recording/paused and currently-playing WAVs are never deleted;
//   4. a later `_loadLocalExports` / `_convertRawOnlyExports` pass does not
//      regenerate the WAV while the marker still matches;
//   5. device state, the auto-delete setting and the frozen 25-key menu-bar
//      snapshot are untouched.
//
// No physical device, BLE link or bridge is involved: `_RecordingBle` records
// every write so "no device command was sent" is directly assertable. The
// final group uses a scripted BLE stand-in for the download-cancellation
// suppression that shares the same controller transfer gates.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/audio/opus_wave.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/state/wav_cleanup_marker_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _settingsDir;
late Directory _exports;
late _RecordingBle _ble;

RecorderController _controller({
  bool loadPersistedState = false,
  Future<String> Function(String path)? wavConverter,
  DateTime Function()? clock,
  Future<OpusSampleVerdict> Function(String path)? opusSampleProbe,
}) {
  final controller = RecorderController(
    loadPersistedState: loadPersistedState,
    ble: _ble,
    wavConverter: wavConverter,
    clock: clock,
    // The host test runner has no libopus, so the production probe would be
    // `unavailable` and fail closed on every WAV cleanup. This suite is about
    // the cleanup contract, not the probe; the production default stays
    // fail-closed and `opus_sample_probe_test.dart` owns the real verdicts.
    opusSampleProbe: opusSampleProbe ?? (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(controller.dispose);
  return controller;
}

Future<void> _until(
  bool Function() done, {
  String? reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(reason ?? 'condition was not reached in time');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

/// Expected storage-strip WAV label for [count] WAVs and the real [bytes].
String _wavLabel(int count, int reclaimableBytes) =>
    'WAV $count · 可清理约 ${StorageSummary.formatBytes(reclaimableBytes)}';

Future<void> _resetLocalState() async {
  if (await _root.exportsDir.exists()) {
    await _root.exportsDir.delete(recursive: true);
  }
  await _root.exportsDir.create(recursive: true);
  for (final path in [
    _root.transcriptsFile.path,
    '${_root.transcriptsFile.path}.tmp',
  ]) {
    final type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type == FileSystemEntityType.file) {
      await File(path).delete();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('wav_cleanup_controller_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'wav_cleanup_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _ble = _RecordingBle();
    _exports = _root.exportsDir;
    await _resetLocalState();
  });

  // ── ① read-only inventory ────────────────────────────────────────────
  test(
    'prepareWavCleanup reports WAV bytes and reclaimable amount only',
    () async {
      final pair = writeWavPair(_exports, 3001, frames: 2);
      final wavOnly = writeWavOnly(_exports, 3002);
      final opusBytes = File(pair.opusPath).lengthSync();
      final wavBytes = File(pair.wavPath).lengthSync();
      final wavOnlyBytes = File(wavOnly).lengthSync();
      final c = _controller();

      await c.refreshLocalFiles();
      final plan = await c.prepareWavCleanup();

      expect(plan.blockedReason, isNull);
      expect(plan.wavCount, 2);
      expect(plan.wavBytes, wavBytes + wavOnlyBytes);
      expect(plan.reclaimableCount, 1);
      expect(plan.reclaimableBytes, wavBytes);
      expect(
        plan.candidates.single.wavPath,
        pair.wavPath,
        reason: 'only the WAV with a provable Opus is reclaimable',
      );
      expect(
        plan.skips.single.reason,
        WavCleanupSkipReason.missingOpus,
        reason: 'the WAV-only recording is listed but never cleanable',
      );

      // Read-only: no file, marker or catalogue row changed.
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(File(pair.opusPath).lengthSync(), opusBytes);
      expect(File(wavOnly).existsSync(), isTrue);
      expect(
        Directory(p.join(_exports.path, WavCleanupMarkerStore.directoryName))
            .existsSync(),
        isFalse,
      );
      expect(c.exportedPaths, unorderedEquals([pair.wavPath, wavOnly]));
      expect(c.storageSummary.wav.count, 2);
      expect(c.storageSummary.wav.bytes, wavBytes + wavOnlyBytes);
      expect(c.storageSummary.wav.reclaimableCount, 1);
      expect(c.storageSummary.wav.reclaimableBytes, wavBytes);
      expect(c.storageSummary.wavLabel, 'WAV 2 · 可清理约 3.8 KB');
      expect(c.exportedPaths.contains(pair.opusPath), isFalse);
    },
  );

  // ── ② confirmed cleanup keeps everything except the WAV ──────────────
  test('a confirmed cleanup keeps Opus, transcript, aliases, duration, '
      'metadata and translation', () async {
    const fileId = 3101;
    final pair = writeWavPair(_exports, fileId, frames: 2, label: '周会');
    final opusBytes = File(pair.opusPath).readAsBytesSync();
    final wavBytes = File(pair.wavPath).lengthSync();

    // Persist a WAV-path transcript + id aliases + metadata/translation the
    // way the app writes them. The controller merges these at startup.
    await TranscriptStore.save(
      byPath: {pair.wavPath: '说话人 1：你好'},
      byFileId: {fileId: '说话人 1：你好'},
      aliasesByPath: {
        pair.wavPath: {'1': '张三'},
      },
      aliasesByFileId: {
        fileId: {'1': '张三'},
      },
      metadata: {
        'file:$fileId': const TranscriptMetadata(
          sourceLanguage: 'zh-CN',
          revision: 3,
        ),
      },
      translations: {
        'file:$fileId': const RecordingTranslation(
          text: 'Hello',
          sourceLanguage: 'zh-CN',
          targetLanguage: 'en',
          provider: SttProvider.soniox,
          sourceRevision: 3,
        ),
      },
    );

    final c = _controller(loadPersistedState: true);
    c.files = [OfflineFileEntry(fileId: fileId, sizeBytes: 40)];
    await _until(
      () => c.exportedPaths.contains(pair.wavPath),
      reason: 'catalogue loaded the WAV',
    );
    await _until(
      () =>
          c.recordingView(RecordingReference(fileId: fileId)).translation !=
          null,
      reason: 'persisted metadata/translation merged',
    );
    // Warm the WAV-keyed duration cache; after cleanup the Opus key must
    // already hold the same value (no async re-read).
    await _until(
      () => c.localDurationForPath(pair.wavPath) != null,
      reason: 'WAV duration loaded',
    );
    final duration = c.localDurationForPath(pair.wavPath);
    expect(duration, const Duration(milliseconds: 40));

    final beforeView = c.recordingView(RecordingReference(fileId: fileId));
    expect(beforeView.path, pair.wavPath);
    expect(beforeView.title, '周会');
    expect(beforeView.text, '张三：你好');
    expect(beforeView.translation!.text, 'Hello');
    expect(c.hasLocalExportCopy(fileId), isTrue);
    expect(await c.hasCompleteLocalExportCopy(fileId), isTrue);
    expect(c.localDurationForPath(pair.wavPath), duration);
    final beforeSnapshot = MenuBarSnapshot.fromController(c).toJson();
    expect(beforeSnapshot.keys, hasLength(25));

    final plan = await c.prepareWavCleanup();
    expect(plan.candidates.single.label, '周会');
    final outcome = await c.executeWavCleanup(plan);

    expect(outcome.refusedReason, isNull);
    expect(outcome.deleted, 1);
    expect(outcome.freedBytes, wavBytes);
    expect(outcome.failed, isEmpty);
    expect(c.errorMessage, isNull);
    expect(c.statusMessage, contains('已清理 1 个 WAV'));

    // Audio: WAV gone, Opus byte-identical.
    expect(File(pair.wavPath).existsSync(), isFalse);
    expect(File(pair.opusPath).readAsBytesSync(), opusBytes);

    // Catalogue: the surviving Opus is the local path / copy for the id.
    expect(c.exportedPaths, [pair.opusPath]);
    expect(c.localPathsByFileId[fileId], pair.opusPath);
    expect(c.hasLocalExportCopy(fileId), isTrue);
    expect(await c.hasCompleteLocalExportCopy(fileId), isTrue);

    // Duration cache moved to the Opus key (non-null synchronously).
    expect(c.localDurationForPath(pair.opusPath), duration);

    // Transcript + alias followed the audio; the WAV key is gone.
    expect(c.transcriptsByPath.containsKey(pair.wavPath), isFalse);
    expect(c.transcriptsByPath[pair.opusPath], '说话人 1：你好');
    expect(c.speakerAliasesByPath[pair.wavPath], isNull);
    expect(c.speakerAliasesByPath[pair.opusPath], {'1': '张三'});
    expect(c.transcriptForPath(pair.opusPath), '张三：你好');

    // View data: label, text and read-only translation survive.
    final afterView = c.recordingView(RecordingReference(fileId: fileId));
    expect(afterView.path, pair.opusPath);
    expect(afterView.title, '周会');
    expect(afterView.text, '张三：你好');
    expect(afterView.translation!.text, 'Hello');
    expect(afterView.sourceLanguage, 'zh-CN');

    // The persisted sidecar lost only the WAV key.
    final persisted = TranscriptStore.decode(
      jsonDecode(await _root.transcriptsFile.readAsString()),
    );
    expect(persisted.byPath.containsKey(pair.wavPath), isFalse);
    expect(persisted.byPath[pair.opusPath], '说话人 1：你好');
    expect(persisted.metadata['file:$fileId']!.revision, 3);
    expect(persisted.translations['file:$fileId']!.text, 'Hello');

    // Marker records the deleted WAV's label + the live Opus fingerprint.
    final marker = await WavCleanupMarkerStore(_exports).read(fileId);
    expect(marker, isNotNull);
    expect(marker!.wavLabel, '周会');
    final live = await WavCleanup.readOpusFingerprint(File(pair.opusPath));
    expect(marker.matches(live!), isTrue);

    // Storage strip reflects the deletion immediately.
    expect(c.storageSummary.wav.count, 0);
    expect(c.storageSummary.wav.reclaimableCount, 0);
    expect(c.storageSummary.wavLabel, 'WAV 0 · 可清理约 0 B');

    // 25-key menu contract unchanged.
    final afterSnapshot = MenuBarSnapshot.fromController(c).toJson();
    expect(afterSnapshot.keys.toList(), beforeSnapshot.keys.toList());
    expect(afterSnapshot, beforeSnapshot);
    expect(afterSnapshot.keys, hasLength(25));
    expect(afterSnapshot.containsKey('wav'), isFalse);
  });

  // ── ③ never delete unsafe / unproven WAVs ────────────────────────────
  test('a WAV without an Opus is never deleted', () async {
    final wavPath = writeWavOnly(_exports, 3201);
    final c = _controller();
    await c.refreshLocalFiles();

    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, isEmpty);
    expect(plan.reclaimableCount, 0);
    expect(plan.skips.single.reason, WavCleanupSkipReason.missingOpus);

    final outcome = await c.executeWavCleanup(plan);
    expect(outcome.deleted, 0);
    expect(outcome.refusedReason, '没有可清理的 WAV');
    expect(File(wavPath).existsSync(), isTrue);
    expect(c.exportedPaths, [wavPath]);
  });

  test('a recording in progress refuses the whole cleanup', () async {
    final pair = writeWavPair(_exports, 3202);
    final c = _controller();
    await c.refreshLocalFiles();
    c.recording = true;

    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, isEmpty);
    expect(plan.blockedReason, isNotNull);
    expect(plan.blockedReason, contains('录音'));
    expect(
      plan.skips.every((skip) => skip.reason == WavCleanupSkipReason.blocked),
      isTrue,
    );

    final outcome = await c.executeWavCleanup(plan);
    expect(outcome.deleted, 0);
    expect(outcome.refusedReason, isNotNull);
    expect(File(pair.wavPath).existsSync(), isTrue);
    expect(File(pair.opusPath).existsSync(), isTrue);
  });

  test('a paused take refuses the whole cleanup', () async {
    final pair = writeWavPair(_exports, 3203);
    final c = _PausedController(ble: _ble);
    addTearDown(c.dispose);
    await c.refreshLocalFiles();
    expect(c.recordingPaused, isTrue);

    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, isEmpty);
    expect(plan.blockedReason, isNotNull);
    expect(plan.blockedReason, contains('录音'));

    final outcome = await c.executeWavCleanup(plan);
    expect(outcome.deleted, 0);
    expect(outcome.refusedReason, isNotNull);
    expect(File(pair.wavPath).existsSync(), isTrue);
    expect(File(pair.opusPath).existsSync(), isTrue);
  });

  test('a device that reports recording refuses the whole cleanup', () async {
    final pair = writeWavPair(_exports, 3204);
    final c = _controller();
    await c.refreshLocalFiles();
    c
      ..connected = true
      ..info = DeviceInfoModel(recording: true, recordingKnown: true);

    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, isEmpty);
    expect(plan.blockedReason, '设备正在录音，请结束后再清理');

    final outcome = await c.executeWavCleanup(plan);
    expect(outcome.deleted, 0);
    expect(outcome.refusedReason, '设备正在录音，请结束后再清理');
    expect(File(pair.wavPath).existsSync(), isTrue);
  });

  test('the currently playing file is skipped and re-checked before delete', () async {
    final pair = writeWavPair(_exports, 3205);
    final c = _controller();
    await c.refreshLocalFiles();

    // Dry-run first: a playing WAV is reported as skipped, not a candidate.
    c.playingPath = pair.wavPath;
    final playingPlan = await c.prepareWavCleanup();
    expect(playingPlan.candidates, isEmpty);
    expect(playingPlan.skips.single.reason, WavCleanupSkipReason.playing);
    c.playingPath = null;

    // A plan built while idle is re-proved per candidate: playback that starts
    // between the sheet and the confirmation still keeps the WAV.
    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, hasLength(1));
    c.playingPath = pair.opusPath;
    final outcome = await c.executeWavCleanup(plan);
    expect(outcome.deleted, 0);
    expect(outcome.failed.join('\n'), contains('正在播放'));
    expect(File(pair.wavPath).existsSync(), isTrue);
    expect(c.exportedPaths.contains(pair.wavPath), isTrue);
  });

  // ── ④ no WAV regeneration after cleanup ─────────────────────────────
  test(
    'a later local-library scan does not regenerate the deleted WAV',
    () async {
      const fileId = 3301;
      final pair = writeWavPair(_exports, fileId, frames: 2, label: '周会');
      final first = _controller();
      await first.refreshLocalFiles();
      final outcome = await first.executeWavCleanup(
        await first.prepareWavCleanup(),
      );
      expect(outcome.deleted, 1);
      expect(File(pair.wavPath).existsSync(), isFalse);

      // A second controller sees only the Opus. Hold the conversion gate: if
      // `_convertRawOnlyExports` tried to convert, releasing the gate would
      // produce a conversion attempt, which surfaces as errorMessage here.
      final gate = Completer<void>();
      OpusWave.debugConvertGate = gate.future;
      addTearDown(() {
        OpusWave.debugConvertGate = null;
        if (!gate.isCompleted) gate.complete();
      });

      final second = _controller();
      await second.refreshLocalFiles();
      await _until(
        () => second.exportedPaths.contains(pair.opusPath),
        reason: 'Opus registered by the scan',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(File(pair.wavPath).existsSync(), isFalse);
      expect(File('${pair.wavPath}.part').existsSync(), isFalse);
      expect(second.exportedPaths, [pair.opusPath]);
      expect(second.localPathsByFileId[fileId], pair.opusPath);
      // The marker restored the deleted WAV's label on the canonical Opus.
      expect(
        second.recordingView(RecordingReference(fileId: fileId)).title,
        '周会',
      );

      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(
        second.errorMessage,
        isNull,
        reason: 'no conversion was attempted for a marker-verified Opus',
      );
      expect(second.exportedPaths, [pair.opusPath]);
      expect(File(pair.wavPath).existsSync(), isFalse);
    },
  );

  test(
    'a changed Opus is converted again despite its cleanup marker',
    () async {
      const fileId = 3302;
      final pair = writeWavPair(_exports, fileId);
      final first = _controller();
      await first.refreshLocalFiles();
      expect(
        (await first.executeWavCleanup(await first.prepareWavCleanup()))
            .deleted,
        1,
      );
      expect(File(pair.wavPath).existsSync(), isFalse);

      // Same id, different bytes: the marker must not suppress the rebuild.
      File(pair.opusPath).writeAsBytesSync(const [], flush: true);

      // A background conversion failure is diagnosis for the log only; it
      // must not replace user copy. Count the attempt through the injected
      // converter instead of waiting for a polluted `errorMessage`.
      final attempted = <String>[];
      final second = _controller(
        wavConverter: (path) async {
          attempted.add(path);
          throw StateError('bad opus');
        },
      );
      await second.refreshLocalFiles();
      // Catalogue loading no longer converts; reproduce the explicit
      // background pass that owns the bytes and prove the marker does not
      // suppress it.
      await second.debugConvertExportToWav(pair.opusPath, background: true);
      expect(attempted, [pair.opusPath]);
      await _settle();
      expect(second.errorMessage, isNull);
      expect(File(pair.wavPath).existsSync(), isFalse);
      expect(File('${pair.wavPath}.part').existsSync(), isFalse);
      expect(second.exportedPaths, [pair.opusPath]);
    },
  );

  test(
    'a WAV deleted by Finder still converts on an explicit pass',
    () async {
      const fileId = 3303;
      final pair = writeWavPair(_exports, fileId);
      // Simulate an out-of-app delete before any marker exists. Catalogue
      // loading no longer converts; the explicit pull/finalize/Wi-Fi pass must
      // still run even though no marker exists.
      File(pair.wavPath).deleteSync();

      final attempted = <String>[];
      final c = _controller(
        wavConverter: (path) async {
          attempted.add(path);
          throw StateError('bad opus');
        },
      );
      await c.refreshLocalFiles();
      await c.debugConvertExportToWav(pair.opusPath, background: true);
      expect(attempted, [pair.opusPath]);
      await _settle();
      expect(c.errorMessage, isNull);
      expect(c.exportedPaths, [pair.opusPath]);
    },
  );

  // ── partial leftovers (`.wav.part` / `.opus.part`) ─────────────────
  group('partial leftovers', () {
    DateTime staleAt() => DateTime.now().subtract(const Duration(hours: 1));

    test(
      'stale partial files are deleted and final exports are untouched',
      () async {
        const fileId = 3701;
        final pair = writeWavPair(_exports, fileId, frames: 2);
        final wavBytesBefore = File(pair.wavPath).readAsBytesSync();
        final opusBytesBefore = File(pair.opusPath).readAsBytesSync();
        final wavPart = File('${pair.wavPath}.part')
          ..writeAsBytesSync(List<int>.filled(120, 1));
        final opusPart = File('${pair.opusPath}.part')
          ..writeAsBytesSync(List<int>.filled(45, 2));
        final incomplete = File(p.join(_exports.path, '3702.opus.incomplete'))
          ..writeAsBytesSync(List<int>.filled(17, 3));
        wavPart.setLastModifiedSync(staleAt());
        opusPart.setLastModifiedSync(staleAt());
        incomplete.setLastModifiedSync(staleAt());

        final c = _controller();
        await c.refreshLocalFiles();
        c.errorMessage = '旧错误';

        final plan = await c.prepareWavCleanup();
        expect(plan.stalePartialCount, 2);
        final before = c.storageSummary.wav;
        expect(before.partialWavCount, 1);
        expect(before.incompleteCount, 2);

        final outcome = await c.executePartialCleanup();

        expect(outcome.deleted, 2);
        expect(outcome.freedBytes, 165);
        expect(outcome.failed, isEmpty);
        expect(outcome.refusedReason, isNull);
        // The storage strip reads this snapshot; deleting the `.part` files
        // must refresh it instead of leaving stale counts behind.
        final after = c.storageSummary.wav;
        expect(after.partialWavCount, 0);
        expect(
          after.incompleteCount,
          1,
          reason: '.opus.incomplete stays inventoried',
        );
        expect(wavPart.existsSync(), isFalse);
        expect(opusPart.existsSync(), isFalse);
        expect(
          incomplete.existsSync(),
          isTrue,
          reason: '.opus.incomplete is the only diagnostic copy of a take',
        );
        expect(File(pair.wavPath).readAsBytesSync(), wavBytesBefore);
        expect(File(pair.opusPath).readAsBytesSync(), opusBytesBefore);
        expect(c.errorMessage, '旧错误');
        expect(_ble.writes, isEmpty, reason: 'local file cleanup only');
        expect(
          Directory(p.join(_exports.path, WavCleanupMarkerStore.directoryName))
              .existsSync(),
          isFalse,
          reason: 'a transient partial has no cleanup marker',
        );
      },
    );

    test('a partial newer than ten minutes is kept', () async {
      const fileId = 3711;
      final pair = writeWavPair(_exports, fileId);
      final fresh = File('${pair.wavPath}.part')
        ..writeAsBytesSync(List<int>.filled(10, 1));
      // Its mtime is the current time: a writer may still be appending.
      final c = _controller();

      final outcome = await c.executePartialCleanup();

      expect(outcome.deleted, 0);
      expect(outcome.failed, isEmpty);
      expect(outcome.refusedReason, '没有可清理的未完成文件');
      expect(fresh.existsSync(), isTrue);
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(File(pair.opusPath).existsSync(), isTrue);
    });

    test(
      'a partial without a numeric file id is never deleted end to end',
      () async {
        final strayWav = File(p.join(_exports.path, 'meeting.wav.part'))
          ..writeAsBytesSync(List<int>.filled(9, 1));
        final strayOpus = File(p.join(_exports.path, 'notes.opus.part'))
          ..writeAsBytesSync(List<int>.filled(9, 2));
        strayWav.setLastModifiedSync(staleAt());
        strayOpus.setLastModifiedSync(staleAt());

        final c = _controller();
        final plan = await c.prepareWavCleanup();
        expect(
          plan.stalePartialCount,
          0,
          reason: 'the app only writes .part files under a numeric file id',
        );

        final outcome = await c.executePartialCleanup();

        expect(outcome.deleted, 0);
        expect(outcome.failed, isEmpty);
        expect(outcome.refusedReason, '没有可清理的未完成文件');
        expect(strayWav.existsSync(), isTrue);
        expect(strayOpus.existsSync(), isTrue);
      },
    );

    test('a conversion that owns the id keeps its partial', () async {
      final opus = File(p.join(_exports.path, '3721.opus'))
        ..writeAsBytesSync(opusPayload(1));
      final part = File(p.join(_exports.path, '3721.wav.part'))
        ..writeAsBytesSync(List<int>.filled(10, 1));
      part.setLastModifiedSync(staleAt());

      // Start a real conversion and hold it before it touches the filesystem:
      // the id has a live `_wavConversions` entry, which closes the whole
      // cleanup.
      final gate = Completer<void>();
      OpusWave.debugConvertGate = gate.future;
      addTearDown(() {
        OpusWave.debugConvertGate = null;
        if (!gate.isCompleted) gate.complete();
      });

      final c = _controller();
      await c.refreshLocalFiles();
      // Catalogue loading no longer converts, so start the in-flight
      // conversion explicitly. The zero-delay lets it register its
      // `_wavConversions` entry before the dry-run reads that gate.
      final conversion = c.debugConvertExportToWav(
        opus.path,
        background: true,
      );
      await Future<void>.delayed(Duration.zero);
      final blocked = await c.prepareWavCleanup();
      expect(blocked.blockedReason, '正在准备播放文件，请稍后重试');

      final outcome = await c.executePartialCleanup();

      expect(outcome.deleted, 0);
      expect(outcome.refusedReason, '正在准备播放文件，请稍后重试');
      expect(part.existsSync(), isTrue);
      expect(opus.existsSync(), isTrue);

      gate.complete();
      await conversion;
      await _settle();
    });

    test('an active BLE download refuses the cleanup', () async {
      final part = File(p.join(_exports.path, '3731.wav.part'))
        ..writeAsBytesSync(List<int>.filled(10, 1));
      part.setLastModifiedSync(staleAt());
      final c = _controller()
        ..downloadingFileId = 3731
        ..phase = AppPhase.busy;

      final outcome = await c.executePartialCleanup();

      expect(outcome.deleted, 0);
      expect(outcome.refusedReason, '当前有导出/下载任务，请稍后重试');
      expect(outcome.failed, isEmpty);
      expect(part.existsSync(), isTrue);
      c
        ..downloadingFileId = null
        ..phase = AppPhase.ready;
    });

    test(
      'a pull starting after the listing stops the batch with its real reason',
      () async {
        // The candidates exist and the up-front gate is open; the pull
        // appears while the directory listing is in flight. The loop's
        // re-check must report the transfer, not the generic "nothing to
        // clean" text. `executePartialCleanup` is synchronous up to its first
        // await, so this assignment lands inside that window deterministically.
        final part = File(p.join(_exports.path, '3761.wav.part'))
          ..writeAsBytesSync(List<int>.filled(11, 1));
        part.setLastModifiedSync(staleAt());
        final c = _controller();

        final work = c.executePartialCleanup();
        c.downloadingFileId = 3761;
        final outcome = await work;
        c.downloadingFileId = null;

        expect(
          outcome.refusedReason,
          '当前有导出/下载任务，请稍后重试',
          reason: 'a busy transport must not be reported as "nothing to clean"',
        );
        expect(outcome.deleted, 0);
        expect(outcome.failed, isEmpty);
        expect(part.existsSync(), isTrue, reason: 'the leftover is kept');
      },
    );

    test(
      'the dry-run stale count is exactly what the partial cleanup deletes',
      () async {
        final now = DateTime.now();
        const staleId = 3741;
        final stale = File(p.join(_exports.path, '$staleId.wav.part'))
          ..writeAsBytesSync(List<int>.filled(23, 1))
          ..setLastModifiedSync(now.subtract(const Duration(minutes: 11)));
        final fresh = File(p.join(_exports.path, '${staleId + 1}.opus.part'))
          ..writeAsBytesSync(List<int>.filled(17, 2))
          ..setLastModifiedSync(now.subtract(const Duration(minutes: 9)));

        final c = _controller(clock: () => now);
        final plan = await c.prepareWavCleanup();

        expect(plan.stalePartialCount, 1);
        expect(plan.stalePartialBytes, 23);

        final outcome = await c.executePartialCleanup();

        expect(plan.stalePartialCount, outcome.deleted);
        expect(outcome.deleted, 1);
        expect(outcome.freedBytes, 23);
        expect(outcome.failed, isEmpty);
        expect(stale.existsSync(), isFalse);
        expect(fresh.existsSync(), isTrue);
      },
    );

    test('a part rewritten after the dry-run is kept', () async {
      final now = DateTime.now();
      const fileId = 3751;
      final part = File(p.join(_exports.path, '$fileId.wav.part'))
        ..writeAsBytesSync(List<int>.filled(19, 1))
        ..setLastModifiedSync(now.subtract(const Duration(minutes: 12)));

      final c = _controller(clock: () => now);
      final plan = await c.prepareWavCleanup();
      expect(plan.stalePartialCount, 1);

      // A writer restarted on the same file after the dry-run: its new mtime
      // is no longer stale, so the executor must re-check and keep it.
      part
        ..writeAsBytesSync(List<int>.filled(21, 3))
        ..setLastModifiedSync(now);

      final outcome = await c.executePartialCleanup();

      expect(outcome.deleted, 0);
      expect(outcome.failed, isEmpty);
      expect(outcome.refusedReason, '没有可清理的未完成文件');
      expect(part.existsSync(), isTrue);
    });
  });

  // ── fail-closed writes ──────────────────────────────────────────────
  test('a marker write failure keeps the WAV and the Opus', () async {
    final pair = writeWavPair(_exports, 3401);
    // Occupy `.wav-cleanup` with a file so the marker directory cannot exist.
    File(p.join(_exports.path, WavCleanupMarkerStore.directoryName))
        .writeAsStringSync('blocked');
    final c = _controller();
    await c.refreshLocalFiles();

    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, hasLength(1));
    final outcome = await c.executeWavCleanup(plan);

    expect(outcome.deleted, 0);
    expect(outcome.failed.single, contains('无法记录清理状态'));
    expect(File(pair.wavPath).existsSync(), isTrue);
    expect(File(pair.opusPath).existsSync(), isTrue);
    expect(c.exportedPaths.contains(pair.wavPath), isTrue);
    expect(c.errorMessage, contains('无法记录清理状态'));
    // The controller is usable again after the failure.
    expect((await c.prepareWavCleanup()).candidates, hasLength(1));
  });

  test(
    'a transcript persistence failure keeps the WAV and rolls back copies',
    () async {
      final pair = writeWavPair(_exports, 3402);
      // A directory at transcripts.json makes the strict write fail.
      await Directory(_root.transcriptsFile.path).create(recursive: true);
      final c = _controller();
      await c.refreshLocalFiles();
      c.transcriptsByPath[pair.wavPath] = '说话人 1：你好';

      final plan = await c.prepareWavCleanup();
      final outcome = await c.executeWavCleanup(plan);

      expect(outcome.deleted, 0);
      expect(outcome.refusedReason, '无法保存转写，WAV 已保留');
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(File(pair.opusPath).existsSync(), isTrue);
      // The in-memory copy made before the strict save was rolled back.
      expect(c.transcriptsByPath.containsKey(pair.opusPath), isFalse);
      expect(c.transcriptsByPath[pair.wavPath], '说话人 1：你好');
      expect(
        Directory(p.join(_exports.path, WavCleanupMarkerStore.directoryName))
            .existsSync(),
        isFalse,
      );
      expect(c.exportedPaths.contains(pair.wavPath), isTrue);
    },
  );

  // ── ⑤ device / auto-delete / menu contract isolation ────────────────
  test(
    'cleanup sends no device command and changes no auto-delete state',
    () async {
      const fileId = 3501;
      final pair = writeWavPair(_exports, fileId, frames: 2);
      final c = _controller();
      await c.refreshLocalFiles();
      c
        ..files = [OfflineFileEntry(fileId: fileId, sizeBytes: 40)]
        ..autoDeleteDeviceRecordings = false;
      final filesBefore = c.files.map(
        (file) => '${file.fileId}/${file.sizeBytes}',
      );
      final snapshotBefore = MenuBarSnapshot.fromController(c).toJson();
      expect(_ble.writes, isEmpty);

      final outcome = await c.executeWavCleanup(await c.prepareWavCleanup());

      expect(outcome.deleted, 1);
      expect(File(pair.wavPath).existsSync(), isFalse);
      expect(_ble.writes, isEmpty, reason: 'no start/stop/delete/list command');
      expect(c.pendingDeviceDeleteCount, 0);
      expect(c.storageSummary.pendingDeletes, 0);
      expect(c.autoDeleteDeviceRecordings, isFalse);
      expect(
        c.files.map((file) => '${file.fileId}/${file.sizeBytes}'),
        filesBefore,
      );
      expect(c.storageSummary.autoDeleteEnabled, isFalse);
      // No settings file was written by the cleanup.
      expect(AppSettingsStore.debugFileOverride!.existsSync(), isFalse);
      // The 25-key menu snapshot is identical before and after.
      final snapshotAfter = MenuBarSnapshot.fromController(c).toJson();
      expect(snapshotAfter.keys.toList(), snapshotBefore.keys.toList());
      expect(snapshotAfter, snapshotBefore);
      expect(snapshotAfter.keys, hasLength(25));
    },
  );

  test('deleting the Opus later removes its cleanup marker', () async {
    const fileId = 3502;
    final pair = writeWavPair(_exports, fileId, label: '周会');
    final c = _controller();
    await c.refreshLocalFiles();
    expect((await c.executeWavCleanup(await c.prepareWavCleanup())).deleted, 1);
    final store = WavCleanupMarkerStore(_exports);
    expect(await store.read(fileId), isNotNull);

    final result = await c.deleteLocalExports([pair.opusPath]);

    expect(result.deleted, 1);
    expect(await store.read(fileId), isNull);
    expect(c.localPathsByFileId.containsKey(fileId), isFalse);
    expect(c.exportedPaths, isEmpty);
    expect(c.errorMessage, isNull);
  });

  // ── ⑦ per-row selection ─────────────────────────────────────────────
  group('per-row selection', () {
    test('a one-id selection deletes only that WAV', () async {
      const firstId = 3601;
      const secondId = 3602;
      final first = writeWavPair(_exports, firstId, frames: 2);
      final second = writeWavPair(_exports, secondId, frames: 1);
      final firstWavBytes = File(first.wavPath).lengthSync();
      final c = _controller();
      await c.refreshLocalFiles();
      c
        ..transcriptsByPath[first.wavPath] = '第一份'
        ..transcriptsByPath[second.wavPath] = '第二份';
      final plan = await c.prepareWavCleanup();
      expect(plan.candidates, hasLength(2));

      final outcome = await c.executeWavCleanup(
        plan,
        selectedWavFileIds: {firstId},
      );

      expect(outcome.deleted, 1);
      expect(outcome.freedBytes, firstWavBytes);
      expect(outcome.failed, isEmpty);
      expect(File(first.wavPath).existsSync(), isFalse);
      expect(
        File(second.wavPath).existsSync(),
        isTrue,
        reason: 'an unselected row keeps its WAV',
      );
      expect(File(second.opusPath).existsSync(), isTrue);
      // The selected take keeps its text under the Opus key; the untouched
      // take keeps its own WAV-keyed row.
      expect(c.transcriptsByPath[first.opusPath], '第一份');
      expect(c.transcriptsByPath.containsKey(first.wavPath), isFalse);
      expect(c.transcriptsByPath[second.wavPath], '第二份');
      expect(c.transcriptsByPath.containsKey(second.opusPath), isFalse);
      final markers = WavCleanupMarkerStore(_exports);
      expect(await markers.read(firstId), isNotNull);
      expect(await markers.read(secondId), isNull);
      expect(c.exportedPaths, containsAll([first.opusPath, second.wavPath]));
      expect(c.exportedPaths, isNot(contains(first.wavPath)));
    });

    test('an empty or stale selection is refused without deleting', () async {
      const fileId = 3603;
      final pair = writeWavPair(_exports, fileId, frames: 2);
      final c = _controller();
      await c.refreshLocalFiles();
      final plan = await c.prepareWavCleanup();

      final empty = await c.executeWavCleanup(
        plan,
        selectedWavFileIds: const {},
      );
      expect(empty.deleted, 0);
      expect(empty.refusedReason, '没有选择要清理的 WAV');

      final stale = await c.executeWavCleanup(
        plan,
        selectedWavFileIds: const {999999},
      );
      expect(stale.deleted, 0);
      expect(stale.refusedReason, '所选 WAV 已变化，请刷新后重试');
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(
        Directory(p.join(_exports.path, WavCleanupMarkerStore.directoryName))
            .existsSync(),
        isFalse,
      );
    });

    test(
      'a null selection keeps the historical delete-all behaviour',
      () async {
        final first = writeWavPair(_exports, 3604, frames: 2);
        final second = writeWavPair(_exports, 3605, frames: 1);
        final c = _controller();
        await c.refreshLocalFiles();
        final plan = await c.prepareWavCleanup();
        expect(plan.candidates, hasLength(2));

        final outcome = await c.executeWavCleanup(plan);

        expect(outcome.deleted, 2);
        expect(File(first.wavPath).existsSync(), isFalse);
        expect(File(second.wavPath).existsSync(), isFalse);
        expect(File(first.opusPath).existsSync(), isTrue);
        expect(File(second.opusPath).existsSync(), isTrue);
      },
    );
  });

  // ── ⑧ Explicit select-all recovery ─────────────────────────────────
  group('explicit select-all cleanup', () {
    test(
      'select-all deletes every proven WAV and keeps Opus bytes, transcripts '
      'and labels',
      () async {
        const labeledId = 3801;
        final labeled = writeWavPair(
          _exports,
          labeledId,
          frames: 2,
          label: '周会',
        );
        final second = writeWavPair(_exports, 3802, frames: 3);
        final third = writeWavPair(_exports, 3803, frames: 1);
        final pairs = [labeled, second, third];
        final opusBefore = {
          for (final pair in pairs)
            pair.opusPath: File(pair.opusPath).readAsBytesSync(),
        };
        final wavBytes = {
          for (final pair in pairs)
            pair.wavPath: File(pair.wavPath).lengthSync(),
        };

        final c = _controller();
        await c.refreshLocalFiles();
        c
          ..transcriptsByPath[labeled.wavPath] = '第一份'
          ..transcriptsByPath[second.wavPath] = '第二份'
          ..transcriptsByPath[third.wavPath] = '第三份';

        final plan = await c.prepareWavCleanup();
        expect(plan.candidates, hasLength(3));
        final selected = plan.candidates
            .map((candidate) => candidate.fileId)
            .toSet();
        expect(selected, {labeledId, 3802, 3803});

        final outcome = await c.executeWavCleanup(
          plan,
          selectedWavFileIds: selected,
        );

        expect(outcome.refusedReason, isNull);
        expect(outcome.deleted, 3);
        expect(
          outcome.freedBytes,
          wavBytes.values.fold<int>(0, (total, bytes) => total + bytes),
        );
        expect(outcome.failed, isEmpty);

        for (final pair in pairs) {
          expect(File(pair.wavPath).existsSync(), isFalse);
          expect(
            File(pair.opusPath).readAsBytesSync(),
            opusBefore[pair.opusPath],
          );
        }
        expect(c.transcriptsByPath[labeled.opusPath], '第一份');
        expect(c.transcriptsByPath[second.opusPath], '第二份');
        expect(c.transcriptsByPath[third.opusPath], '第三份');
        expect(c.transcriptsByPath.containsKey(labeled.wavPath), isFalse);
        expect(c.exportedPaths.where((path) => path.endsWith('.wav')), isEmpty);
        expect(c.localPathsByFileId[labeledId], labeled.opusPath);
        // The deleted WAV's label survives on the canonical Opus row.
        expect(
          c.recordingView(RecordingReference(fileId: labeledId)).title,
          '周会',
        );

        // A fresh scan sees only marker-verified Opus files: no WAV rebuild.
        final attempts = <String>[];
        final restarted = _controller(
          wavConverter: (path) async {
            attempts.add(path);
            throw StateError('a marker-verified Opus must not be converted');
          },
        );
        await restarted.refreshLocalFiles();
        await _until(
          () => restarted.exportedPaths.length == 3,
          reason: 'the three surviving Opus files were registered',
        );
        await _settle();
        expect(attempts, isEmpty);
        for (final pair in pairs) {
          expect(File(pair.wavPath).existsSync(), isFalse);
        }
        expect(
          restarted.recordingView(RecordingReference(fileId: labeledId)).title,
          '周会',
        );
      },
    );

    test('a candidate that changes after the scan is kept while select-all '
        'deletes the rest', () async {
      final kept = writeWavPair(_exports, 3811, frames: 2, label: '保留');
      final second = writeWavPair(_exports, 3812, frames: 2);
      final third = writeWavPair(_exports, 3813, frames: 1);
      final keptOpusBefore = File(kept.opusPath).readAsBytesSync();
      final secondWavBytes = File(second.wavPath).lengthSync();
      final thirdWavBytes = File(third.wavPath).lengthSync();

      final c = _controller();
      await c.refreshLocalFiles();
      c
        ..transcriptsByPath[kept.wavPath] = '保留的转写'
        ..transcriptsByPath[second.wavPath] = '清理的转写';

      final plan = await c.prepareWavCleanup();
      expect(plan.candidates, hasLength(3));
      final selected = plan.candidates
          .map((candidate) => candidate.fileId)
          .toSet();

      // The user confirmed the dry-run, then one WAV changed on disk.
      final keptFile = File(kept.wavPath);
      keptFile.writeAsBytesSync([
        ...keptFile.readAsBytesSync(),
        0,
      ], flush: true);

      final outcome = await c.executeWavCleanup(
        plan,
        selectedWavFileIds: selected,
      );

      expect(outcome.deleted, 2);
      expect(outcome.freedBytes, secondWavBytes + thirdWavBytes);
      expect(outcome.failed, hasLength(1));
      expect(outcome.failed.single, contains(p.basename(kept.wavPath)));
      expect(outcome.failed.single, contains('文件已变化'));

      // The changed WAV and its Opus/transcript are untouched.
      expect(File(kept.wavPath).existsSync(), isTrue);
      expect(File(kept.opusPath).readAsBytesSync(), keptOpusBefore);
      expect(c.transcriptsByPath[kept.wavPath], '保留的转写');
      expect(c.transcriptsByPath.containsKey(kept.opusPath), isFalse);

      // The two unchanged candidates were deleted and kept their text.
      expect(File(second.wavPath).existsSync(), isFalse);
      expect(File(third.wavPath).existsSync(), isFalse);
      expect(c.transcriptsByPath[second.opusPath], '清理的转写');
      expect(c.transcriptsByPath.containsKey(second.wavPath), isFalse);
      expect(c.exportedPaths, contains(kept.wavPath));

      // Only the deleted candidates got a cleanup marker.
      final markers = WavCleanupMarkerStore(_exports);
      expect(await markers.read(3811), isNull);
      expect(await markers.read(3812), isNotNull);
      expect(await markers.read(3813), isNotNull);
    });

    test('loading the local library never deletes a WAV on its own', () async {
      final pair = writeWavPair(_exports, 3821, frames: 2);
      final c = _controller(loadPersistedState: true);
      await _until(
        () => c.exportedPaths.contains(pair.wavPath),
        reason: 'the startup scan registered the WAV',
      );
      await _settle();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(File(pair.opusPath).existsSync(), isTrue);
      expect(
        Directory(p.join(_exports.path, WavCleanupMarkerStore.directoryName))
            .existsSync(),
        isFalse,
        reason: 'no cleanup ran, so no marker was written',
      );
      final plan = await c.prepareWavCleanup();
      expect(plan.reclaimableCount, 1);
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(_ble.writes, isEmpty);
    });
  });

  // ── cancellation suppression vs a refused batch ─────────────────────
  //
  // `downloadFilesOverBle` retires a user's cancellation only after every
  // gate has passed. A refused call never reaches the wire, so it must not
  // re-enable the id for the background pass (which would also re-lock the
  // delete gate). The transfer gates are shared with WAV cleanup, so this
  // regression lives in the controller suite.
  group('cancelled download suppression', () {
    test('a batch refused by a busy transfer keeps the cancellation', () async {
      const cancelledId = 3901;
      const otherId = 3902;
      final ble = _PullBle();
      final c = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;
      addTearDown(() async {
        c.dispose();
        await Future<void>.delayed(Duration.zero);
        await ble.dispose();
      });

      final first = c.downloadFileOverBle(
        OfflineFileEntry(fileId: cancelledId, sizeBytes: 40),
      );
      await _until(
        () => ble.downloads.contains(cancelledId),
        reason: 'the manual pull reached 1A/07',
      );
      c.cancelBleDownload();
      await first.timeout(const Duration(seconds: 3));
      expect(c.statusMessage, '已取消下载');

      // A refused batch (an in-flight device delete owns the link) must not
      // retire the cancellation: the next background pass would otherwise
      // re-pull the id the user explicitly cancelled.
      c.deletingDeviceFileIds.add(99);
      final refused = await c.downloadFilesOverBle([cancelledId]);
      expect(refused.downloaded, 0);
      expect(refused.remainingIds, [cancelledId]);
      expect(c.errorMessage, '当前传输结束后再下载');
      expect(ble.downloads, [
        cancelledId,
      ], reason: 'a refused batch never reaches the wire');
      c.deletingDeviceFileIds.clear();

      // The complete inventory still lists the cancelled id; only the other
      // recording may be pulled by the background pass.
      await c.listFiles();
      ble.filePage([otherId, cancelledId]);
      await _until(
        () => ble.downloads.length == 2,
        reason: 'the background pass pulled the un-cancelled id',
      );
      // Finish the only allowed pull. The background pass must then end; a
      // retired suppression would make it pull the cancelled id next.
      ble.finish();
      await _until(
        () => !c.autoTransferActive,
        reason:
            'the background pass stopped without re-pulling the cancelled id',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(ble.downloads, [
        cancelledId,
        otherId,
      ], reason: 'a refused batch must not clear the cancellation suppression');
    });
  });

  // ── storage strip reclaimable size while cleanup is gated ───────────
  group('storage strip reclaimable size while cleanup is gated', () {
    test(
      'the strip keeps the real reclaimable WAV size during a recording',
      () async {
        var now = DateTime(2026, 1, 1, 12);
        final pairA = writeWavPair(_exports, 4301, frames: 1);
        final pairB = writeWavPair(_exports, 4302, frames: 2);
        final totalBytes =
            File(pairA.wavPath).lengthSync() + File(pairB.wavPath).lengthSync();
        final expectedLabel = _wavLabel(2, totalBytes);
        final c = _controller(clock: () => now);
        c.exportedPaths = [pairA.wavPath, pairB.wavPath];
        c.localPathsByFileId.addAll({4301: pairA.wavPath, 4302: pairB.wavPath});

        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wav.reclaimableCount, 2);
        expect(c.storageSummary.wav.reclaimableBytes, totalBytes);
        expect(c.storageSummary.wavLabel, expectedLabel);

        c.recording = true;
        now = now.add(const Duration(seconds: 11));
        await c.refreshLocalStorageUsage();

        expect(c.storageSummary.wav.count, 2);
        expect(c.storageSummary.wav.reclaimableCount, 2);
        expect(c.storageSummary.wav.reclaimableBytes, totalBytes);
        expect(c.storageSummary.wavLabel, expectedLabel);
      },
    );

    test(
      'opening the cleanup sheet during a recording keeps the strip real and '
      'does not poison the strip cache',
      () async {
        var now = DateTime(2026, 1, 1, 12);
        final pairA = writeWavPair(_exports, 4311, frames: 1);
        final pairB = writeWavPair(_exports, 4312, frames: 2);
        final totalBytes =
            File(pairA.wavPath).lengthSync() + File(pairB.wavPath).lengthSync();
        final expectedLabel = _wavLabel(2, totalBytes);
        final c = _controller(clock: () => now);
        c.exportedPaths = [pairA.wavPath, pairB.wavPath];
        c.localPathsByFileId.addAll({4311: pairA.wavPath, 4312: pairB.wavPath});

        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wavLabel, expectedLabel);

        c.recording = true;
        now = now.add(const Duration(seconds: 1));
        final plan = await c.prepareWavCleanup();
        expect(plan.blockedReason, '录音正在使用，请结束后再清理');
        expect(plan.candidates, isEmpty);
        expect(c.storageSummary.wav.reclaimableBytes, totalBytes);
        expect(c.storageSummary.wavLabel, expectedLabel);

        // Inside the 10 s window: the blocked sheet scan must not have
        // replaced the cached strip plan.
        now = now.add(const Duration(seconds: 1));
        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wav.reclaimableBytes, totalBytes);
        expect(c.storageSummary.wavLabel, expectedLabel);
      },
    );

    test(
      'a recording still refuses whole and partial cleanup from an idle plan',
      () async {
        final now = DateTime(2026, 1, 1, 12);
        final pair = writeWavPair(_exports, 4321, frames: 2);
        final c = _controller(clock: () => now);
        c.exportedPaths = [pair.wavPath];
        c.localPathsByFileId[4321] = pair.wavPath;
        final part = File('${pair.wavPath}.part')
          ..writeAsBytesSync(List<int>.filled(12, 1));
        part.setLastModifiedSync(now.subtract(const Duration(hours: 1)));

        final idlePlan = await c.prepareWavCleanup();
        expect(idlePlan.blockedReason, isNull);
        expect(idlePlan.candidates, hasLength(1));

        c.recording = true;
        final outcome = await c.executeWavCleanup(idlePlan);
        expect(outcome.deleted, 0);
        expect(outcome.refusedReason, isNotNull);
        expect(outcome.refusedReason, contains('录音'));
        expect(
          Directory(p.join(_exports.path, WavCleanupMarkerStore.directoryName))
              .existsSync(),
          isFalse,
        );
        expect(File(pair.wavPath).existsSync(), isTrue);
        expect(File(pair.opusPath).existsSync(), isTrue);

        final partial = await c.executePartialCleanup();
        expect(partial.deleted, 0);
        expect(partial.refusedReason, isNotNull);
        expect(partial.refusedReason, contains('录音'));
        expect(part.existsSync(), isTrue);
      },
    );

    test('the strip stays real for a paused take and a running transfer while '
        'both plans remain blocked', () async {
      var now = DateTime(2026, 1, 1, 12);
      final pairA = writeWavPair(_exports, 4331, frames: 1);
      final pairB = writeWavPair(_exports, 4332, frames: 2);
      final totalBytes =
          File(pairA.wavPath).lengthSync() + File(pairB.wavPath).lengthSync();
      final expectedLabel = _wavLabel(2, totalBytes);

      final paused = _SwitchablePausedController(ble: _ble, clock: () => now);
      addTearDown(paused.dispose);
      paused.exportedPaths = [pairA.wavPath, pairB.wavPath];
      paused.localPathsByFileId.addAll({
        4331: pairA.wavPath,
        4332: pairB.wavPath,
      });
      await paused.refreshLocalStorageUsage();
      expect(paused.storageSummary.wavLabel, expectedLabel);

      paused.paused = true;
      now = now.add(const Duration(seconds: 11));
      await paused.refreshLocalStorageUsage();
      expect(paused.storageSummary.wav.reclaimableBytes, totalBytes);
      expect(paused.storageSummary.wavLabel, expectedLabel);
      final pausedPlan = await paused.prepareWavCleanup();
      expect(pausedPlan.candidates, isEmpty);
      expect(pausedPlan.blockedReason, contains('录音'));
      expect(paused.storageSummary.wavLabel, expectedLabel);

      var transferNow = DateTime(2026, 1, 1, 12);
      final c = _controller(clock: () => transferNow);
      c.exportedPaths = [pairA.wavPath, pairB.wavPath];
      c.localPathsByFileId.addAll({4331: pairA.wavPath, 4332: pairB.wavPath});
      await c.refreshLocalStorageUsage();
      expect(c.storageSummary.wavLabel, expectedLabel);

      c.downloadingFileId = 4333;
      transferNow = transferNow.add(const Duration(seconds: 11));
      await c.refreshLocalStorageUsage();
      expect(c.storageSummary.wav.reclaimableBytes, totalBytes);
      expect(c.storageSummary.wavLabel, expectedLabel);
      final transferPlan = await c.prepareWavCleanup();
      expect(transferPlan.candidates, isEmpty);
      expect(transferPlan.blockedReason, '当前有导出/下载任务，请稍后重试');
      expect(c.storageSummary.wavLabel, expectedLabel);
      c.downloadingFileId = null;
    });

    test(
      'the strip scan still excludes a playing WAV during a recording',
      () async {
        var now = DateTime(2026, 1, 1, 12);
        final pairA = writeWavPair(_exports, 4341, frames: 1);
        final pairB = writeWavPair(_exports, 4342, frames: 2);
        final wavABytes = File(pairA.wavPath).lengthSync();
        final wavBBytes = File(pairB.wavPath).lengthSync();
        final c = _controller(clock: () => now);
        c.exportedPaths = [pairA.wavPath, pairB.wavPath];
        c.localPathsByFileId.addAll({4341: pairA.wavPath, 4342: pairB.wavPath});

        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wav.reclaimableBytes, wavABytes + wavBBytes);

        c.recording = true;
        c.playingPath = pairA.wavPath;
        now = now.add(const Duration(seconds: 11));
        await c.refreshLocalStorageUsage();

        expect(c.storageSummary.wav.count, 2);
        expect(c.storageSummary.wav.reclaimableCount, 1);
        expect(c.storageSummary.wav.reclaimableBytes, wavBBytes);
        expect(c.storageSummary.wavLabel, _wavLabel(2, wavBBytes));
      },
    );

    test(
      'after the take ends the strip stays real and cleanup is unblocked',
      () async {
        var now = DateTime(2026, 1, 1, 12);
        final pairA = writeWavPair(_exports, 4351, frames: 1);
        final pairB = writeWavPair(_exports, 4352, frames: 2);
        final totalBytes =
            File(pairA.wavPath).lengthSync() + File(pairB.wavPath).lengthSync();
        final expectedLabel = _wavLabel(2, totalBytes);
        final c = _controller(clock: () => now);
        c.exportedPaths = [pairA.wavPath, pairB.wavPath];
        c.localPathsByFileId.addAll({4351: pairA.wavPath, 4352: pairB.wavPath});

        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wavLabel, expectedLabel);

        c.recording = true;
        now = now.add(const Duration(seconds: 11));
        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wavLabel, expectedLabel);

        c.recording = false;
        now = now.add(const Duration(seconds: 11));
        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wav.reclaimableBytes, totalBytes);
        expect(c.storageSummary.wavLabel, expectedLabel);

        final plan = await c.prepareWavCleanup();
        expect(plan.blockedReason, isNull);
        expect(plan.candidates, hasLength(2));
        expect(plan.reclaimableBytes, totalBytes);
        expect(c.storageSummary.wavLabel, expectedLabel);
      },
    );

    test(
      'an idle strip scan answers the next refreshes inside the 10 s window, '
      'take or no take',
      () async {
        var now = DateTime(2026, 1, 1, 12);
        final pairA = writeWavPair(_exports, 4371, frames: 1);
        final bytesA = File(pairA.wavPath).lengthSync();
        final c = _controller(clock: () => now);
        c.exportedPaths = [pairA.wavPath];
        c.localPathsByFileId[4371] = pairA.wavPath;

        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wav.reclaimableCount, 1);
        expect(c.storageSummary.wav.reclaimableBytes, bytesA);

        // A second WAV appears while a take records. Inside the window the
        // strip answers from the scan it already made instead of listing the
        // directory again.
        c.recording = true;
        final pairB = writeWavPair(_exports, 4372, frames: 2);
        c.exportedPaths = [pairA.wavPath, pairB.wavPath];
        c.localPathsByFileId[4372] = pairB.wavPath;
        now = now.add(const Duration(seconds: 1));
        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wav.reclaimableCount, 1);
        expect(c.storageSummary.wav.reclaimableBytes, bytesA);

        // Once the window is over the strip scans again and, the take
        // notwithstanding, reports the new file.
        now = now.add(const Duration(seconds: 10));
        await c.refreshLocalStorageUsage();
        expect(c.storageSummary.wav.reclaimableCount, 2);
        expect(
          c.storageSummary.wav.reclaimableBytes,
          bytesA + File(pairB.wavPath).lengthSync(),
        );
      },
    );

    test('a scan failure shows 0 B on the strip and a blocked sheet plan never '
        'overwrites it', () async {
      var now = DateTime(2026, 1, 1, 12);
      final pairA = writeWavPair(_exports, 4361, frames: 1);
      final pairB = writeWavPair(_exports, 4362, frames: 2);
      final totalBytes =
          File(pairA.wavPath).lengthSync() + File(pairB.wavPath).lengthSync();
      final expectedLabel = _wavLabel(2, totalBytes);
      final zeroLabel = _wavLabel(0, 0);
      final c = _controller(clock: () => now);
      c.exportedPaths = [pairA.wavPath, pairB.wavPath];
      c.localPathsByFileId.addAll({4361: pairA.wavPath, 4362: pairB.wavPath});

      await c.refreshLocalStorageUsage();
      expect(c.storageSummary.wavLabel, expectedLabel);

      final chmod = Process.runSync('chmod', ['000', _exports.path]);
      addTearDown(() {
        Process.runSync('chmod', ['755', _exports.path]);
      });
      expect(chmod.exitCode, 0, reason: chmod.stderr.toString());

      now = now.add(const Duration(seconds: 11));
      final failurePlan = await c.prepareWavCleanup();
      expect(failurePlan.blockedReason, '无法读取本地录音目录，请稍后重试');
      expect(failurePlan.candidates, isEmpty);
      expect(c.storageSummary.wavLabel, expectedLabel);

      now = now.add(const Duration(seconds: 1));
      await c.refreshLocalStorageUsage();
      expect(c.storageSummary.wav.count, 0);
      expect(c.storageSummary.wav.reclaimableBytes, 0);
      expect(c.storageSummary.wavLabel, zeroLabel);

      final restore = Process.runSync('chmod', ['755', _exports.path]);
      expect(restore.exitCode, 0, reason: restore.stderr.toString());
      now = now.add(const Duration(seconds: 1));
      final goodPlan = await c.prepareWavCleanup();
      expect(goodPlan.blockedReason, isNull);
      expect(goodPlan.candidates, hasLength(2));
      expect(c.storageSummary.wavLabel, expectedLabel);

      // An unblocked sheet scan refreshes the strip cache, so the refresh
      // right after it keeps the real size instead of the cached failure.
      now = now.add(const Duration(seconds: 1));
      await c.refreshLocalStorageUsage();
      expect(c.storageSummary.wav.reclaimableBytes, totalBytes);
      expect(c.storageSummary.wavLabel, expectedLabel);
    });
  });
}

/// Minimal BLE stand-in: every command is recorded so a test can assert the
/// local cleanup never touched the device.
class _RecordingBle extends BleService {
  final List<List<int>> writes = <List<int>>[];

  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
  }
}

/// A paused take: the real getter is derived from an open session, but every
/// cleanup gate reads this getter, so overriding it exercises the exact gate.
class _PausedController extends RecorderController {
  _PausedController({required BleService ble})
    : super(
        loadPersistedState: false,
        ble: ble,
        // Same reason as `_controller`: no libopus on the host runner.
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      );

  @override
  bool get recordingPaused => true;
}

/// A take that can be paused in-process so one test can compare the idle and
/// paused strip scans on the same controller.
class _SwitchablePausedController extends RecorderController {
  _SwitchablePausedController({required BleService ble, super.clock})
    : super(
        loadPersistedState: false,
        ble: ble,
        // Same reason as `_controller`: no libopus on the host runner.
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      );

  bool paused = false;

  @override
  bool get recordingPaused => paused;
}

/// BLE stand-in that answers `1A/07` pulls and `1B/0E` listings.
///
/// Only the frames the cancellation-suppression test needs are implemented;
/// the slice/head shapes match the production `BleFilePull` fixture used by
/// `ble_download_controller_test.dart`.
class _PullBle extends FakeBleServiceBase {
  final List<int> downloads = <int>[];
  final List<List<int>> writes = <List<int>>[];

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x07) {
      final id = readU32Le(Uint8List.fromList(frame), 13);
      downloads.add(id);
      _emit(0x07, Uint8List(10));
    }
  }

  /// A complete `1B/0E` page. The default 20 list units are one 160 B frame.
  void filePage(List<int> ids, {int listSize = 20}) {
    final data = ByteData(2 + ids.length * 12)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 12, ids[i], Endian.little);
      data.setUint32(6 + i * 12, ids[i] + 1, Endian.little);
      data.setUint32(10 + i * 12, listSize, Endian.little);
    }
    _emit(0x0E, data.buffer.asUint8List(), cmdType: 0x1B);
  }

  /// One synthetic frame plus the file-done frame.
  void finish() {
    emitSlice(0);
    _emit(0x0A, Uint8List(10));
  }

  /// One `1A/08` slice: 9-byte prefix + `[seq u32][flags][160 B payload]`.
  void emitSlice(int seq) {
    final raw = Uint8List(175)..fillRange(15, 174, 1);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    raw[14] = 0xBC;
    _emit(0x08, raw);
  }

  void _emit(int id, Uint8List payload, {int cmdType = 0x1A}) =>
      packetController.add(
        DecodedPacket(
          raw: Uint8List(0),
          statusByte: 1,
          cmdType: cmdType,
          cmdId: id,
          payload: payload,
        ),
      );

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}
