// Read-only statistics: the cleanup dry-run and the storage strip must
// report WAV, canonical Opus and leftover `.opus.incomplete`/`.opus.part`
// counts and bytes without ever turning them into candidates.
//
// `.opus.bin` is device ciphertext: it is counted separately and never joins
// the tracked total. Everything here is read-only; no file is deleted.

import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;

/// Fixed clock for the stale-partial rule. The `.part` / `.opus.incomplete`
/// fixtures below are stamped two hours before it.
final DateTime _fixedNow = DateTime(2026, 1, 1, 12, 30);
final DateTime _oldLeftoverAt = DateTime(2026, 1, 1, 12);

int _write(String name, List<int> bytes) {
  final file = File(p.join(_exports.path, name))..writeAsBytesSync(bytes);
  return file.lengthSync();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('wav_cleanup_stats_');
    _exports = _root.exportsDir;
    AppSettingsStore.debugFileOverride = File(
      p.join(_root.root.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  group('inventory and plan statistics', () {
    late Map<String, int> sizes;
    late Map<int, String> catalogPaths;

    setUp(() async {
      if (await _exports.exists()) await _exports.delete(recursive: true);
      await _exports.create(recursive: true);

      // 5001: a provable pair that may be cleaned.
      final proven = writeWavPair(_exports, 5001, frames: 2);
      // 5002: a WAV with no raw Opus (listed, never reclaimable).
      final wavOnly = writeWavOnly(_exports, 5002, frames: 1);
      // 5003: Opus only, no WAV.
      final opusOnly = File(p.join(_exports.path, '5003.opus'))
        ..writeAsBytesSync(opusPayload(4));
      // 5009: a provable pair with a leftover partial slice beside it. The
      // partial must not count as a second Opus (duplicateOpus) and must not
      // stop the cleanup.
      final withPartial = writeWavPair(_exports, 5009, frames: 1);
      sizes = {
        'provenWav': File(proven.wavPath).lengthSync(),
        'wavOnly': File(wavOnly).lengthSync(),
        'provenOpus': File(proven.opusPath).lengthSync(),
        'opusOnly': opusOnly.lengthSync(),
        'withPartialWav': File(withPartial.wavPath).lengthSync(),
        'withPartialOpus': File(withPartial.opusPath).lengthSync(),
        'incomplete': _write('5004.opus.incomplete', List<int>.filled(123, 1)),
        'part': _write('5005.opus.part', List<int>.filled(45, 2)),
        'withPartialIncomplete': _write(
          '5009.opus.incomplete',
          List<int>.filled(17, 3),
        ),
        'rawOpus': _write('5006.opus.bin', List<int>.filled(789, 4)),
        'partialWav': _write('5007.wav.part', List<int>.filled(11, 5)),
      };
      // A playable sidecar is neither WAV nor Opus inventory.
      _write('5008.ogg', List<int>.filled(12, 6));
      // Pin every transient leftover to the same old instant so the stale
      // `.part` account is deterministic (`.opus.incomplete` must stay out of
      // it even when old).
      for (final name in const [
        '5004.opus.incomplete',
        '5005.opus.part',
        '5007.wav.part',
        '5009.opus.incomplete',
      ]) {
        File(p.join(_exports.path, name)).setLastModifiedSync(_oldLeftoverAt);
      }
      catalogPaths = {
        5001: proven.wavPath,
        5002: wavOnly,
        5009: withPartial.wavPath,
      };
    });

    test('entries classifies partial files without counting others', () async {
      final entries = await WavCleanup.entries(_exports);

      expect(entries.map((entry) => entry.name).toList(), [
        '5001.opus',
        '5001.wav',
        '5002.wav',
        '5003.opus',
        '5004.opus.incomplete',
        '5005.opus.part',
        '5006.opus.bin',
        '5007.wav.part',
        '5009.opus',
        '5009.opus.incomplete',
        '5009.wav',
      ]);
      final kinds = {for (final entry in entries) entry.name: entry.kind};
      expect(kinds['5001.wav'], WavCleanupEntryKind.wav);
      expect(kinds['5001.opus'], WavCleanupEntryKind.opus);
      expect(kinds['5003.opus'], WavCleanupEntryKind.opus);
      expect(kinds['5004.opus.incomplete'], WavCleanupEntryKind.incompleteOpus);
      expect(kinds['5005.opus.part'], WavCleanupEntryKind.incompleteOpus);
      expect(kinds['5007.wav.part'], WavCleanupEntryKind.partialWav);
      expect(kinds['5009.opus.incomplete'], WavCleanupEntryKind.incompleteOpus);
      expect(kinds['5006.opus.bin'], WavCleanupEntryKind.rawOpus);
      expect(
        entries.any((entry) => entry.name.endsWith('.ogg')),
        isFalse,
        reason: 'a playable sidecar is neither WAV nor Opus inventory',
      );
      // `isOpus`/`isWav` keep their original meaning: only the final
      // catalogue WAV and the canonical raw stream.
      final incomplete = entries.singleWhere(
        (entry) => entry.name == '5004.opus.incomplete',
      );
      expect(incomplete.isOpus, isFalse);
      expect(incomplete.isWav, isFalse);
      final partialWav = entries.singleWhere(
        (entry) => entry.name == '5007.wav.part',
      );
      expect(partialWav.isWav, isFalse);
      expect(partialWav.isOpus, isFalse);
      expect(partialWav.fileId, 5007);
      expect(partialWav.bytes, sizes['partialWav']);
    });

    test('the plan reports every kind and a tracked total', () async {
      final entries = await WavCleanup.entries(_exports);
      final plan = await WavCleanup.evaluate(
        entries: entries,
        catalogPaths: catalogPaths,
        blockedReason: null,
        isLocked: (_, _, _) => false,
        isPlaying: (_, _) => false,
        now: _fixedNow,
      );

      final expectedWav =
          sizes['provenWav']! + sizes['wavOnly']! + sizes['withPartialWav']!;
      final expectedOpus =
          sizes['provenOpus']! + sizes['opusOnly']! + sizes['withPartialOpus']!;
      final expectedIncomplete =
          sizes['incomplete']! +
          sizes['part']! +
          sizes['withPartialIncomplete']!;
      final expectedPartialWav = sizes['partialWav']!;
      expect(plan.wavCount, 3);
      expect(plan.wavBytes, expectedWav);
      expect(plan.opusCount, 3);
      expect(plan.opusBytes, expectedOpus);
      expect(plan.incompleteCount, 3);
      expect(plan.incompleteBytes, expectedIncomplete);
      expect(plan.partialWavCount, 1);
      expect(plan.partialWavBytes, expectedPartialWav);
      expect(plan.rawOpusCount, 1);
      expect(plan.rawOpusBytes, sizes['rawOpus']);
      expect(
        plan.trackedBytes,
        expectedWav + expectedOpus + expectedIncomplete + expectedPartialWav,
        reason:
            'tracked = WAV + canonical Opus + partial Opus + partial WAV, '
            'no .opus.bin',
      );

      // The stale-partial estimate comes from the same listing/clock as the
      // executor's dry-run: exactly the old `.wav.part` and `.opus.part`, and
      // no `.opus.incomplete`. It is not added to `trackedBytes` a second time.
      final staleEntries = WavCleanup.stalePartialEntries(
        entries,
        now: _fixedNow,
      );
      expect(plan.stalePartialCount, staleEntries.length);
      expect(plan.stalePartialCount, 2);
      expect(plan.stalePartialBytes, sizes['part']! + sizes['partialWav']!);
      expect(
        staleEntries.map((entry) => entry.name).toList()..sort(),
        ['5005.opus.part', '5007.wav.part'],
      );
      expect(
        staleEntries.fold<int>(0, (total, entry) => total + entry.bytes),
        plan.stalePartialBytes,
      );

      // Candidates stay exactly the proven pairs: the partial slice beside
      // 5009 must not be mistaken for a second Opus.
      expect(
        plan.candidates.map((candidate) => candidate.fileId).toList()..sort(),
        [5001, 5009],
      );
      expect(
        plan.reclaimableBytes,
        sizes['provenWav']! + sizes['withPartialWav']!,
      );
      expect(plan.skips, hasLength(1));
      expect(plan.skips.single.fileId, 5002);
      expect(plan.skips.single.reason, WavCleanupSkipReason.missingOpus);

      // Statistics-only files never reach the candidate or skip lists.
      final listedPaths = {
        ...plan.candidates.map((candidate) => candidate.wavPath),
        ...plan.skips.map((skip) => skip.path),
      };
      expect(
        listedPaths.any((path) => path.endsWith('.opus.incomplete')),
        isFalse,
      );
      expect(listedPaths.any((path) => path.endsWith('.opus.part')), isFalse);
      expect(listedPaths.any((path) => path.endsWith('.opus.bin')), isFalse);
    });

    test('a blocked plan still reports the same inventory', () async {
      final open = await WavCleanup.evaluate(
        entries: await WavCleanup.entries(_exports),
        catalogPaths: catalogPaths,
        blockedReason: null,
        isLocked: (_, _, _) => false,
        isPlaying: (_, _) => false,
        now: _fixedNow,
      );
      final blocked = await WavCleanup.evaluate(
        entries: await WavCleanup.entries(_exports),
        catalogPaths: catalogPaths,
        blockedReason: '录音正在使用，请结束后再清理',
        isLocked: (_, _, _) => false,
        isPlaying: (_, _) => false,
        now: _fixedNow,
      );

      expect(blocked.blockedReason, '录音正在使用，请结束后再清理');
      expect(blocked.candidates, isEmpty);
      expect(blocked.wavCount, open.wavCount);
      expect(blocked.wavBytes, open.wavBytes);
      expect(blocked.opusCount, open.opusCount);
      expect(blocked.opusBytes, open.opusBytes);
      expect(blocked.incompleteCount, open.incompleteCount);
      expect(blocked.incompleteBytes, open.incompleteBytes);
      expect(blocked.partialWavCount, open.partialWavCount);
      expect(blocked.partialWavBytes, open.partialWavBytes);
      expect(blocked.rawOpusCount, open.rawOpusCount);
      expect(blocked.rawOpusBytes, open.rawOpusBytes);
      expect(blocked.stalePartialCount, open.stalePartialCount);
      expect(blocked.stalePartialBytes, open.stalePartialBytes);
      expect(blocked.trackedBytes, open.trackedBytes);
      expect(blocked.skips, hasLength(open.wavCount));
      expect(
        blocked.skips.every(
          (skip) => skip.reason == WavCleanupSkipReason.blocked,
        ),
        isTrue,
      );
    });
  });

  test('WavStorageBreakdown exposes the same tracked total', () {
    const breakdown = WavStorageBreakdown(
      count: 3,
      bytes: 600,
      reclaimableCount: 1,
      reclaimableBytes: 400,
      opusCount: 2,
      opusBytes: 200,
      incompleteCount: 2,
      incompleteBytes: 30,
      partialWavCount: 1,
      partialWavBytes: 40,
    );
    expect(breakdown.trackedBytes, 870);
    expect(breakdown.partialWavCount, 1);
    expect(breakdown.partialWavBytes, 40);
    expect(breakdown.hasFiles, isTrue);
    expect(breakdown.hasReclaimable, isTrue);

    const summary = StorageSummary(
      deviceUsedKb: null,
      deviceTotalKb: null,
      localCount: 5,
      localBytes: 999,
      pendingDeletes: 0,
      autoDeleteEnabled: true,
      wav: breakdown,
    );
    // The WAV label keeps its historical meaning: full WAV bytes, not the
    // tracked total.
    expect(summary.wavLabel, 'WAV 3 · 可清理约 400 B');
    expect(summary.localLabel, '5 个 · 999 B');
  });

  test('prepareWavCleanup maps the plan onto the storage breakdown', () async {
    if (await _exports.exists()) await _exports.delete(recursive: true);
    await _exports.create(recursive: true);
    const fileId = 6001;
    final pair = writeWavPair(_exports, fileId, frames: 2);
    final wavOnly = writeWavOnly(_exports, 6002, frames: 1);
    final incomplete = _write('6004.opus.incomplete', List<int>.filled(64, 7));
    final partialWav = _write('6006.wav.part', List<int>.filled(33, 9));
    _write('6005.opus.bin', List<int>.filled(99, 8));
    // No Opus-only id here: catalogue loading never converts (and this
    // controller keeps `autoGenerateWav` off), so an Opus-only id cannot leave
    // a `正在准备播放文件` gate behind. Opus-only inventory is covered by the
    // pure plan tests above.
    final c = RecorderController(loadPersistedState: false, ble: _SilentBle());
    addTearDown(c.dispose);
    await c.refreshLocalFiles();

    final plan = await c.prepareWavCleanup();
    final wav = c.storageSummary.wav;

    expect(plan.blockedReason, isNull);
    expect(wav.count, plan.wavCount);
    expect(wav.bytes, plan.wavBytes);
    expect(wav.reclaimableCount, plan.reclaimableCount);
    expect(wav.reclaimableBytes, plan.reclaimableBytes);
    expect(wav.opusCount, plan.opusCount);
    expect(wav.opusBytes, plan.opusBytes);
    expect(wav.incompleteCount, plan.incompleteCount);
    expect(wav.incompleteBytes, plan.incompleteBytes);
    expect(wav.partialWavCount, plan.partialWavCount);
    expect(wav.partialWavBytes, plan.partialWavBytes);
    expect(wav.partialWavCount, 1);
    expect(wav.partialWavBytes, partialWav);
    expect(wav.trackedBytes, plan.trackedBytes);
    expect(
      wav.trackedBytes,
      wav.bytes + wav.opusBytes + wav.incompleteBytes + wav.partialWavBytes,
    );
    expect(wav.opusCount, 1);
    expect(wav.opusBytes, File(pair.opusPath).lengthSync());
    expect(wav.incompleteBytes, incomplete);
    expect(c.storageSummary.localCount, 3);
    expect(File(pair.wavPath).existsSync(), isTrue);
    expect(File(wavOnly).existsSync(), isTrue);
    // Read-only: the dry-run never deletes.
    expect(await _root.transcriptsFile.exists(), isFalse);
  });
}

class _SilentBle extends BleService {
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
}
