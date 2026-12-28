// Maintenance cost of the persistent local-export provenance index.
//
// Every catalogue rebuild ranks recorded Opus/WAV pairs, the first load adopts
// every unrecorded export of a single known device, and each new recording
// mints an identity. Those operations must be proportional to the records
// they actually touch, never a rescan of the whole record table, while every
// lookup keeps returning exactly what a full rescan would compute and an
// identity is never reused.
//
// All files are synthetic and live under a private temporary directory; no
// device, socket or fixed port is involved. Timings are printed for
// diagnostics only and are never asserted.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const String _deviceA = 'recorder-A';
const String _deviceB = 'recorder-B';
const String _deviceC = 'recorder-C';

late Directory _root;
late Directory _exportsDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await Directory.systemTemp.createTemp('anker_prov_index_maint_');
    _exportsDir = Directory(
      p.join(_root.path, AppPaths.appDirName, 'exports'),
    );
    AppPaths.debugRootOverride = _root;
  });

  tearDownAll(() async {
    await _drain(AppSettingsStore.debugDrainPendingWrites());
    await _drain(TranscriptStore.debugDrainPendingWrites());
    await _drain(ExportProvenanceIndex.debugDrainPendingWrites());
    if (p.equals(AppPaths.debugRootOverride?.path ?? '', _root.path)) {
      AppPaths.debugRootOverride = null;
    }
    try {
      if (await _root.exists()) await _root.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    await _resetExportsDir();
  });

  tearDown(() async {
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });

  // RED: fails at `expect(scans, 0)` until the rank fold reads the per-file-id
  // index instead of scanning every record for every recorded WAV.
  test(
    'catalogue rank fold consults the per-file-id index without scanning the table',
    () async {
      const sizes = <int>[500, 1000, 2000, 5000];
      const base = 1752000000;
      for (final count in sizes) {
        await _resetExportsDir();
        final opusBytes = List<int>.filled(160, 0x55);
        final wavBytes = _oneFrameWav();
        final index = ExportProvenanceIndex(enabled: false);
        final entries = <OfflineFileEntry>[];
        final preferredByIndex = <String>[];
        for (var i = 0; i < count; i++) {
          final id = base + i;
          final opusPath = p.join(_exportsDir.path, '$id.opus');
          final wavPath = p.join(_exportsDir.path, '$id.wav');
          File(opusPath).writeAsBytesSync(opusBytes);
          File(wavPath).writeAsBytesSync(wavBytes);
          entries.add(OfflineFileEntry(fileId: id, sizeBytes: 20));
          final opusIdentity = i + 1;
          // Every fifth recording carries a WAV derivative recorded at an
          // older identity, so its rank is 0 and the Opus row wins; the other
          // pairs share their identity and the WAV still wins the tie.
          final wavIdentity = i % 5 == 0 ? i : i + 1;
          index.recordVerified(
            path: opusPath,
            role: ExportFileRole.opus,
            origin: ExportOrigin.ble,
            identity: opusIdentity,
            sourceVersion: 1,
            sourceBytes: 160,
            deviceId: _deviceA,
            bytes: 160,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: _digest(id),
          );
          index.recordDerivative(
            path: wavPath,
            origin: ExportOrigin.wifi,
            identity: wavIdentity,
            sourceVersion: 1,
            sourceBytes: 160,
            deviceId: _deviceA,
            bytes: wavBytes.length,
            modifiedUs: 1,
            changedUs: 2,
            sampleDigest: _digest(id + 7),
          );
          preferredByIndex.add(i % 5 == 0 ? opusPath : wavPath);
        }

        final ble = _FakeBle();
        final c = _controller(ble: ble, exportProvenance: index);
        c
          ..activeDevice = _device(_deviceA)
          ..files = entries;
        try {
          await c.refreshLocalFiles();
          expect(
            c.exportedPaths.length,
            count,
            reason: 'every recording has exactly one preferred local row',
          );
          expect(
            c.exportedPaths.toSet(),
            preferredByIndex.toSet(),
            reason: 'the rank fold prefers the current WAV or the matching Opus',
          );

          // The first row (identity 1, WAV identity 0) is the Opus; deleting
          // it removes both siblings and leaves every other preferred row.
          final target = preferredByIndex.first;
          final targetId = ExportCatalog.fileIdFromPath(target)!;
          final expectedRemaining = preferredByIndex.skip(1).toList();

          // Oracle: the documented rank rule evaluated through the public
          // index API and the public catalogue fold. Computed before sampling
          // the visit counter so its own lookups are never measured.
          final oracleWatch = Stopwatch()..start();
          final expected = ExportCatalog.newestPathsFirst(
            expectedRemaining,
            rank: (path) => _oracleRank(index, path),
          );
          oracleWatch.stop();

          final scansBefore = index.debugTableScanVisitCountForTesting;
          final watch = Stopwatch()..start();
          final result = await c.deleteLocalExports(<String>[target]);
          watch.stop();
          final scans = index.debugTableScanVisitCountForTesting - scansBefore;
          _log(
            'timing rank-fold r=$count delete_us=${watch.elapsedMicroseconds} '
            'delete_ms=${_ms(watch.elapsedMicroseconds)} '
            'table_visits=$scans '
            'oracle_us=${oracleWatch.elapsedMicroseconds}',
          );

          expect(result.failed, isEmpty);
          expect(result.deleted, 1);
          expect(File(target).existsSync(), isFalse);
          expect(File(p.join(_exportsDir.path, '$targetId.wav')).existsSync(),
              isFalse,
              reason: 'the derivative sibling belongs to the same recording');
          expect(
            scans,
            0,
            reason: 'rebuilding the catalogue must not scan the record table',
          );
          expect(
            c.exportedPaths,
            expected,
            reason: 'the folded catalogue matches the documented rank rule',
          );
          expect(c.exportedPaths.length, count - 1);
          expect(c.localPathsByFileId.length, count - 1);
          expect(c.localPathsByFileId[targetId], isNull);
          for (final path in c.exportedPaths) {
            expect(
              c.localPathsByFileId[ExportCatalog.fileIdFromPath(path)],
              path,
              reason: 'localPathsByFileId stays the projection of exportedPaths',
            );
          }
        } finally {
          await _drainAndDispose(c, ble);
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  // RED: fails at `expect(scans, 0)` until bulk adoption reads the known
  // device set once per 32-path slice and derives lookups from the index.
  test(
    'bulk legacy adoption reads the device set once per slice without scanning the table',
    () async {
      const sizes = <int>[500, 1000, 2000, 5000];
      const base = 1753000000;
      final rawOpus = List<int>.filled(160, 0x55);
      for (final count in sizes) {
        await _resetExportsDir();
        final entries = <OfflineFileEntry>[];
        final paths = <String>[];
        for (var i = 0; i < count; i++) {
          final id = base + i;
          final path = p.join(_exportsDir.path, '$id.opus');
          File(path).writeAsBytesSync(rawOpus);
          paths.add(path);
          entries.add(OfflineFileEntry(fileId: id, sizeBytes: 20));
        }
        final index = ExportProvenanceIndex(enabled: false);
        final ble = _FakeBle();
        final c = _controller(ble: ble, exportProvenance: index);
        c
          ..activeDevice = _device(_deviceA)
          ..files = entries;
        try {
          final scansBefore = index.debugTableScanVisitCountForTesting;
          final watch = Stopwatch()..start();
          await c.refreshLocalFiles();
          watch.stop();
          final scans = index.debugTableScanVisitCountForTesting - scansBefore;
          _log(
            'timing legacy-adoption r=$count us=${watch.elapsedMicroseconds} '
            'ms=${_ms(watch.elapsedMicroseconds)} table_visits=$scans',
          );

          expect(
            scans,
            0,
            reason:
                'bulk legacy adoption must not rescan the record table per file',
          );
          for (final path in paths) {
            final record = index.recordFor(path);
            expect(record, isNotNull,
                reason: 'every unrecorded export is adopted');
            expect(record!.identity, ExportProvenanceIndex.legacyIdentity);
            expect(record.origin, ExportOrigin.legacy);
            expect(record.role, ExportFileRole.opus);
            expect(record.deviceId, _deviceA);
            expect(record.sourceVersion, 1);
            expect(record.sourceBytes, 160);
            expect(record.bytes, 160);
            expect(record.liveToken, isNull);
          }
          expect(index.knownDeviceIds, <String>{_deviceA});
          expect(
            index.nextIdentity,
            1,
            reason: 'legacy adoption never mints an identity',
          );
          expect(c.exportedPaths.length, count);
          expect(() => index.debugValidateDerivedState(), returnsNormally);
        } finally {
          await _drainAndDispose(c, ble);
        }
      }

      // ── mid-batch device change ──────────────────────────────────────
      const total = 100;
      const switchAfter = 7;
      const slice = 32;
      await _resetExportsDir();
      const switchBase = 1754000000;
      final entries = <OfflineFileEntry>[];
      final paths = <String>[];
      for (var i = 0; i < total; i++) {
        final id = switchBase + i;
        final path = p.join(_exportsDir.path, '$id.opus');
        File(path).writeAsBytesSync(rawOpus);
        paths.add(path);
        entries.add(OfflineFileEntry(fileId: id, sizeBytes: 20));
      }
      late RecorderController controller;
      final index = _SwitchingDeviceIndex(
        switchAfter: switchAfter,
        onSwitch: () => controller.lastKnownDevice = _device(_deviceB),
      );
      final ble = _FakeBle();
      controller = _controller(ble: ble, exportProvenance: index);
      controller
        ..activeDevice = _device(_deviceA)
        ..files = entries;
      try {
        await controller.refreshLocalFiles();
        final oracleAdopted = _expectedAdoptedPrefix(
          total: total,
          switchAfter: switchAfter,
          slice: slice,
        );
        expect(oracleAdopted, slice);
        expect(
          index.adoptions,
          oracleAdopted,
          reason:
              'a device change stops adoption at the next slice boundary, not mid-slice',
        );
        expect(
          index.adoptionsAfterSwitch,
          oracleAdopted - switchAfter,
          reason: 'the rest of the current slice is still adopted with its '
              'device set',
        );
        final recorded = <String>[
          for (final path in paths)
            if (index.recordFor(path) != null) path,
        ];
        expect(recorded.length, oracleAdopted);
        for (final path in recorded) {
          final record = index.recordFor(path)!;
          expect(record.identity, ExportProvenanceIndex.legacyIdentity);
          expect(record.deviceId, _deviceA);
        }
        expect(controller.lastKnownDevice?.id, _deviceB);
        expect(index.knownDeviceIds, <String>{_deviceA});
        expect(() => index.debugValidateDerivedState(), returnsNormally);

        // A later refresh with two known devices adopts nothing more.
        await controller.refreshLocalFiles();
        expect(index.adoptions, oracleAdopted);
        expect(
          paths.where((path) => index.recordFor(path) != null).length,
          oracleAdopted,
        );
        expect(() => index.debugValidateDerivedState(), returnsNormally);
      } finally {
        await _drainAndDispose(controller, ble);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  // RED: fails at `expect(scans, 0)` until allocation reads a derived maximum
  // instead of scanning every record on each call.
  test(
    'identity allocation never scans the record table and never reuses an identity',
    () async {
      const records = 2000;
      const calls = 10000;
      const base = 1770000000;
      final index = ExportProvenanceIndex(enabled: false);
      final pathsByIdentity = <int, String>{};
      final recordsByPath = <String, ExportProvenanceRecord>{};
      for (var i = 0; i < records; i++) {
        final id = base + i;
        final path = p.join(_exportsDir.path, '$id.opus');
        // Identities descend from the record count to one, so the maximum is
        // the first inserted record rather than the last one.
        final identity = records - i;
        final record = index.recordVerified(
          path: path,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: identity,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: _deviceA,
          bytes: 160,
          modifiedUs: 1,
          changedUs: 2,
          sampleDigest: _digest(id),
        );
        pathsByIdentity[identity] = path;
        recordsByPath[record.path] = record;
      }
      const maxRecorded = records;
      expect(index.nextIdentity, maxRecorded + 1);

      // The counter is sampled before any validator call could have cleared a
      // lazy maximum: the whole allocation loop, including its first call,
      // must stay off the record table.
      final scansBefore = index.debugTableScanVisitCountForTesting;
      final watch = Stopwatch()..start();
      final allocated = <int>[];
      for (var i = 0; i < calls; i++) {
        allocated.add(index.allocateIdentity());
      }
      watch.stop();
      final scans = index.debugTableScanVisitCountForTesting - scansBefore;

      var strictlyIncreasing = true;
      for (var i = 1; i < allocated.length; i++) {
        if (allocated[i] <= allocated[i - 1]) strictlyIncreasing = false;
      }
      final allAboveRecorded = allocated.every((id) => id > maxRecorded);
      final noneLegacy = allocated.every((id) => id >= 1);
      _log(
        'timing identity-allocation records=$records calls=$calls '
        'us=${watch.elapsedMicroseconds} ms=${_ms(watch.elapsedMicroseconds)} '
        'table_visits=$scans',
      );
      expect(
        scans,
        0,
        reason: 'allocating an identity must not scan the record table',
      );
      expect(allocated.first, maxRecorded + 1,
          reason: 'the first identity continues above the recorded maximum');
      expect(allAboveRecorded, isTrue,
          reason: 'every allocated identity is above every recorded identity');
      expect(noneLegacy, isTrue, reason: 'the legacy identity 0 is never issued');
      expect(strictlyIncreasing, isTrue,
          reason: 'allocated identities strictly increase and are never reused');
      expect(allocated.last, maxRecorded + calls);
      expect(index.nextIdentity, maxRecorded + calls + 1);
      expect(() => index.debugValidateDerivedState(), returnsNormally);

      // ── forgetting the maximum holder never frees its identity ───────
      index.forget(pathsByIdentity[maxRecorded]!);
      expect(index.recordFor(pathsByIdentity[maxRecorded]!), isNull);
      final scansBeforeForgetAlloc = index.debugTableScanVisitCountForTesting;
      final afterForget = index.allocateIdentity();
      final forgetScans =
          index.debugTableScanVisitCountForTesting - scansBeforeForgetAlloc;
      expect(afterForget, maxRecorded + calls + 1,
          reason: 'removing a record never lowers the next identity');
      expect(afterForget, greaterThan(allocated.last));
      expect(forgetScans, lessThanOrEqualTo(records - 1),
          reason: 'at most one lazy maximum recomputation over the table');
      expect(() => index.debugValidateDerivedState(), returnsNormally);

      // Forgetting the maximum holder before any allocation also keeps the
      // counter moving forward instead of handing the freed identity out.
      final small = ExportProvenanceIndex(enabled: false);
      final smallPaths = <String>[];
      for (final identity in <int>[10, 20, 30]) {
        final path = p.join(_exportsDir.path, '${base + 1000 + identity}.opus');
        small.recordVerified(
          path: path,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: identity,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: _deviceA,
          bytes: 160,
          modifiedUs: 1,
          changedUs: 2,
          sampleDigest: _digest(identity),
        );
        smallPaths.add(path);
      }
      small.forget(smallPaths.last);
      expect(small.allocateIdentity(), 31,
          reason: 'the identity of a forgotten record is never reused');
      expect(() => small.debugValidateDerivedState(), returnsNormally);

      // ── a persisted index with a damaged counter ─────────────────────
      final damagedFile = File(
        p.join(_root.path, 'damaged_next_identity.json'),
      );
      damagedFile.writeAsStringSync(
        jsonEncode(
          _document(
            nextIdentity: 1,
            records: recordsByPath.values.toList(),
          ),
        ),
        flush: true,
      );
      final reloaded = ExportProvenanceIndex(
        enabled: true,
        debugFile: damagedFile,
      );
      await reloaded.load();
      expect(reloaded.isLoaded, isTrue);
      expect(reloaded.loadFailed, isFalse);
      final scansBeforeReloadAlloc =
          reloaded.debugTableScanVisitCountForTesting;
      final afterReload = reloaded.allocateIdentity();
      final reloadScans =
          reloaded.debugTableScanVisitCountForTesting -
          scansBeforeReloadAlloc;
      expect(afterReload, maxRecorded + 1,
          reason: 'a damaged counter resumes above every recorded identity');
      expect(afterReload, greaterThan(maxRecorded));
      expect(reloaded.nextIdentity, maxRecorded + 2);
      expect(reloadScans, lessThanOrEqualTo(records),
          reason: 'the load recomputes the maximum at most once');
      expect(() => reloaded.debugValidateDerivedState(), returnsNormally);
      await reloaded.flush();
      await reloaded.close();
      await ExportProvenanceIndex.debugDrainPendingWrites();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  // RED: fails at the `0` visit assertion over the repeated allocations after
  // a bulk removal until the derived maximum is maintained lazily.
  test(
    'bulk removals and max overwrites keep the derived index cheap and consistent',
    () async {
      const count = 5000;
      const half = count ~/ 2;
      const base = 1780000000;
      final index = ExportProvenanceIndex(enabled: false);
      final pathsByIdentity = <int, String>{};
      for (var i = 0; i < count; i++) {
        final id = base + i;
        final path = p.join(_exportsDir.path, '$id.opus');
        final identity = i + 1;
        index.recordVerified(
          path: path,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: identity,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: _deviceA,
          bytes: 160,
          modifiedUs: 1,
          changedUs: 2,
          sampleDigest: _digest(id),
        );
        pathsByIdentity[identity] = path;
      }
      expect(() => index.debugValidateDerivedState(), returnsNormally);

      // ── phase 1: remove the 2500 highest identities one by one ───────
      final scansBeforeForget = index.debugTableScanVisitCountForTesting;
      for (var identity = count; identity > half; identity--) {
        index.forget(pathsByIdentity[identity]!);
      }
      final forgetScans =
          index.debugTableScanVisitCountForTesting - scansBeforeForget;
      expect(
        forgetScans,
        0,
        reason: 'removing records one by one must not scan the record table',
      );
      expect(index.recordFor(pathsByIdentity[count]!), isNull);
      expect(index.recordFor(pathsByIdentity[half]!), isNotNull);
      expect(() => index.debugValidateDerivedState(), returnsNormally);

      // ── phase 2: removing the holder of the maximum and allocating ────
      // The first allocation may pay for one lazy pass over what is left of
      // the table; the counter is sampled before that pass can happen.
      index.forget(pathsByIdentity[half]!);
      const recordsRemaining = half - 1;
      final scansBeforeFirstAlloc = index.debugTableScanVisitCountForTesting;
      final first = index.allocateIdentity();
      final firstAllocScans =
          index.debugTableScanVisitCountForTesting - scansBeforeFirstAlloc;
      _log(
        'timing bulk-removal forget_scans=$forgetScans '
        'first_alloc_scans=$firstAllocScans remaining=$recordsRemaining',
      );
      expect(firstAllocScans, lessThanOrEqualTo(half),
          reason: 'at most one lazy pass over the remaining records');
      expect(firstAllocScans, lessThanOrEqualTo(recordsRemaining),
          reason: 'the lazy pass visits only the records that remain');
      expect(first, greaterThan(half),
          reason: 'the next identity is above every remaining identity');
      expect(first, count + 1,
          reason: 'identities freed by removal are never issued again');
      expect(index.nextIdentity, count + 2);
      expect(() => index.debugValidateDerivedState(), returnsNormally);

      // ── phase 3: further allocations never scan again ────────────────
      final scansBeforeAllocs = index.debugTableScanVisitCountForTesting;
      var previous = first;
      var strictlyIncreasing = true;
      for (var i = 0; i < 9999; i++) {
        final next = index.allocateIdentity();
        if (next <= previous) strictlyIncreasing = false;
        previous = next;
      }
      expect(
        index.debugTableScanVisitCountForTesting - scansBeforeAllocs,
        0,
        reason: 'once the maximum is known, allocations never rescan the table',
      );
      expect(strictlyIncreasing, isTrue);
      expect(previous, count + 1 + 9999);
      expect(index.nextIdentity, count + 1 + 10000);
      expect(() => index.debugValidateDerivedState(), returnsNormally);

      // ── phase 4: pruning the rest of the table never scans ───────────
      final scansBeforePrune = index.debugTableScanVisitCountForTesting;
      final pruned = index.pruneMissing(const <String>{});
      final pruneScans =
          index.debugTableScanVisitCountForTesting - scansBeforePrune;
      expect(
        pruneScans,
        0,
        reason: 'a bulk prune must not scan the table per removed record',
      );
      expect(pruned, recordsRemaining);
      final scansBeforePruneAlloc = index.debugTableScanVisitCountForTesting;
      final afterPrune = index.allocateIdentity();
      final pruneAllocScans =
          index.debugTableScanVisitCountForTesting - scansBeforePruneAlloc;
      _log(
        'timing bulk-removal prune_scans=$pruneScans '
        'prune_alloc_scans=$pruneAllocScans',
      );
      expect(pruneAllocScans, lessThanOrEqualTo(recordsRemaining));
      expect(afterPrune, count + 1 + 10000,
          reason: 'pruning records never reissues their identities');
      expect(index.nextIdentity, count + 1 + 10001);
      expect(() => index.debugValidateDerivedState(), returnsNormally);

      // ── phase 5: forgetting the records of one missing file id ───────
      final missingDir = Directory(p.join(_root.path, 'gone-dir'));
      await missingDir.create(recursive: true);
      final missingIndex = ExportProvenanceIndex(enabled: false);
      const missingId = 1888000001;
      final missingPaths = <String>[
        p.join(missingDir.path, '$missingId.opus'),
        p.join(missingDir.path, '$missingId.wav'),
        p.join(missingDir.path, '${missingId}_alt.opus'),
      ];
      for (var i = 0; i < missingPaths.length; i++) {
        missingIndex.recordVerified(
          path: missingPaths[i],
          role: missingPaths[i].endsWith('.wav')
              ? ExportFileRole.wav
              : ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: i + 1,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: _deviceA,
          bytes: 160,
          modifiedUs: 1,
          changedUs: 2,
          sampleDigest: _digest(i + 1),
        );
      }
      const keepId = 1888000002;
      final keepPath = p.join(missingDir.path, '$keepId.opus');
      File(keepPath).writeAsBytesSync(List<int>.filled(160, 0x22), flush: true);
      missingIndex.recordVerified(
        path: keepPath,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 10,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(11),
      );
      expect(() => missingIndex.debugValidateDerivedState(), returnsNormally);
      final forgotten = missingIndex.forgetMissingForFileId(missingId);
      expect(forgotten, missingPaths.length,
          reason: 'every record of the missing recording is forgotten');
      expect(missingIndex.recordsForFileId(missingId), isEmpty);
      expect(missingIndex.recordFor(keepPath), isNotNull);
      expect(missingIndex.recordFor(keepPath)!.identity, 10);
      expect(missingIndex.recordsForFileId(keepId), hasLength(1));
      expect(missingIndex.knownDeviceIds, <String>{_deviceA});
      expect(missingIndex.nextIdentity, 11);
      expect(missingIndex.forgetMissingForFileId(missingId), 0);
      expect(() => missingIndex.debugValidateDerivedState(), returnsNormally);

      // ── phase 6: overwriting the maximum holder with a lower identity ─
      final overwrite = ExportProvenanceIndex(enabled: false);
      final lowPath = p.join(_exportsDir.path, '1891000001.opus');
      final maxPath = p.join(_exportsDir.path, '1891000002.opus');
      final midPath = p.join(_exportsDir.path, '1891000003.opus');
      final initial = <(String, int)>[
        (lowPath, 100),
        (maxPath, 300),
        (midPath, 200),
      ];
      for (final entry in initial) {
        overwrite.recordVerified(
          path: entry.$1,
          role: ExportFileRole.opus,
          origin: ExportOrigin.ble,
          identity: entry.$2,
          sourceVersion: 1,
          sourceBytes: 160,
          deviceId: _deviceA,
          bytes: 160,
          modifiedUs: 1,
          changedUs: 2,
          sampleDigest: _digest(entry.$2),
        );
      }
      expect(overwrite.nextIdentity, 301);
      expect(() => overwrite.debugValidateDerivedState(), returnsNormally);
      final scansBeforeOverwrite = overwrite.debugTableScanVisitCountForTesting;
      overwrite.recordVerified(
        path: maxPath,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 5,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(5),
      );
      expect(
        overwrite.debugTableScanVisitCountForTesting - scansBeforeOverwrite,
        0,
        reason: 'replacing the maximum holder must not scan the table',
      );
      final scansBeforeOverwriteAlloc =
          overwrite.debugTableScanVisitCountForTesting;
      final afterOverwrite = overwrite.allocateIdentity();
      final overwriteAllocScans =
          overwrite.debugTableScanVisitCountForTesting -
          scansBeforeOverwriteAlloc;
      _log('timing bulk-removal overwrite_alloc_scans=$overwriteAllocScans');
      expect(overwriteAllocScans, lessThanOrEqualTo(3),
          reason: 'at most one lazy pass after the maximum holder drops');
      expect(afterOverwrite, greaterThan(200),
          reason: 'the next identity is above every identity still recorded');
      expect(afterOverwrite, 301,
          reason: 'a previously held identity is never reused');
      expect(overwrite.nextIdentity, 302);
      expect(() => overwrite.debugValidateDerivedState(), returnsNormally);
      final scansBeforeSecond = overwrite.debugTableScanVisitCountForTesting;
      expect(overwrite.allocateIdentity(), 302);
      expect(
        overwrite.debugTableScanVisitCountForTesting - scansBeforeSecond,
        0,
      );
      expect(() => overwrite.debugValidateDerivedState(), returnsNormally);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  // LOCK: passes on the baseline once the validator member exists (as a
  // no-op) and after the change; it pins that the derived structures never
  // disagree with a full recomputation, whatever mutation produced them.
  test(
    'the derived index validator stays clean through every mutation',
    () async {
      final index = ExportProvenanceIndex(enabled: false);
      final oracle = _ProvenanceOracle();
      final dir = _exportsDir;
      final path100 = p.join(dir.path, '100.opus');
      final path101 = p.join(dir.path, '101.opus');
      final path102 = p.join(dir.path, '102.opus');
      final path102Wav = p.join(dir.path, '102.wav');
      final renamed101 = p.join(dir.path, '101_renamed.opus');
      final path103 = p.join(dir.path, '103.opus');
      final path102Live = p.join(dir.path, '102_live.opus');
      final path104 = p.join(dir.path, '104.opus');
      final path105 = p.join(dir.path, '105.opus');
      final absentSource = p.join(dir.path, '999.opus');
      final absentTarget = p.join(dir.path, '998.opus');

      // 1. adoptLegacy registers identity zero.
      final adopted = index.adoptLegacy(
        path: path100,
        fileId: 100,
        role: ExportFileRole.opus,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 11,
        changedUs: 12,
        sampleDigest: _digest(1),
      );
      final expectedAdopted = _record(
        path: _norm(path100),
        fileId: 100,
        role: ExportFileRole.opus,
        identity: 0,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.legacy,
        bytes: 160,
        modifiedUs: 11,
        changedUs: 12,
        sampleDigest: _digest(1),
      );
      expect(adopted.toJson(), expectedAdopted.toJson());
      oracle.put(expectedAdopted);
      _expectIndexMatches(index, oracle, 'adoptLegacy');

      // 2. recordVerified stores an explicit identity.
      final verified = index.recordVerified(
        path: path101,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 3,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 21,
        changedUs: 22,
        sampleDigest: _digest(2),
      );
      final expectedVerified = _record(
        path: _norm(path101),
        fileId: 101,
        role: ExportFileRole.opus,
        identity: 3,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 21,
        changedUs: 22,
        sampleDigest: _digest(2),
      );
      expect(verified.toJson(), expectedVerified.toJson());
      oracle.put(expectedVerified);
      _expectIndexMatches(index, oracle, 'recordVerified');

      // 3. recordLiveOpen mints the next identity.
      final liveIdentity = oracle.mint();
      expect(liveIdentity, 4);
      final live = index.recordLiveOpen(
        path: path102,
        fileId: 102,
        deviceId: _deviceA,
        liveToken: 7,
        bytes: 160,
        sourceVersion: 1,
        sourceBytes: 160,
        modifiedUs: 31,
        changedUs: 32,
        sampleDigest: _digest(3),
      );
      final expectedLive = _record(
        path: _norm(path102),
        fileId: 102,
        role: ExportFileRole.opus,
        identity: liveIdentity,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.live,
        bytes: 160,
        modifiedUs: 31,
        changedUs: 32,
        sampleDigest: _digest(3),
        liveToken: 7,
      );
      expect(live.toJson(), expectedLive.toJson());
      oracle.put(expectedLive);
      _expectIndexMatches(index, oracle, 'recordLiveOpen');

      // 4. checkpointLive refreshes facts and keeps identity and version.
      final checked = index.checkpointLive(
        path: path102,
        bytes: 320,
        sourceBytes: 320,
        modifiedUs: 33,
        changedUs: 34,
        sampleDigest: _digest(4),
      );
      final expectedChecked = _record(
        path: _norm(path102),
        fileId: 102,
        role: ExportFileRole.opus,
        identity: liveIdentity,
        sourceVersion: 1,
        sourceBytes: 320,
        deviceId: _deviceA,
        origin: ExportOrigin.live,
        bytes: 320,
        modifiedUs: 33,
        changedUs: 34,
        sampleDigest: _digest(4),
        liveToken: 7,
      );
      expect(checked?.toJson(), expectedChecked.toJson());
      oracle.put(expectedChecked);
      _expectIndexMatches(index, oracle, 'checkpointLive');
      expect(
        index.checkpointLive(
          path: renamed101,
          bytes: 160,
          sourceBytes: 160,
          modifiedUs: 1,
          changedUs: 2,
          sampleDigest: _digest(5),
        ),
        isNull,
        reason: 'a checkpoint without a record mutates nothing',
      );
      _expectIndexMatches(index, oracle, 'checkpointLive on an absent record');

      // 5. recordDerivative stores a WAV of the same recording.
      final derivative = index.recordDerivative(
        path: path102Wav,
        origin: ExportOrigin.wifi,
        identity: liveIdentity,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 1964,
        modifiedUs: 41,
        changedUs: 42,
        sampleDigest: _digest(5),
      );
      final expectedDerivative = _record(
        path: _norm(path102Wav),
        fileId: 102,
        role: ExportFileRole.wav,
        identity: liveIdentity,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.wifi,
        bytes: 1964,
        modifiedUs: 41,
        changedUs: 42,
        sampleDigest: _digest(5),
      );
      expect(derivative.toJson(), expectedDerivative.toJson());
      oracle.put(expectedDerivative);
      _expectIndexMatches(index, oracle, 'recordDerivative');

      // 6. advanceSourceVersion moves the source version up, with and
      // without facts.
      final advanced = index.advanceSourceVersion(
        path: path102,
        sourceBytes: 480,
        modifiedUs: 51,
        changedUs: 52,
        sampleDigest: _digest(6),
      );
      final expectedAdvanced = _record(
        path: _norm(path102),
        fileId: 102,
        role: ExportFileRole.opus,
        identity: liveIdentity,
        sourceVersion: 2,
        sourceBytes: 480,
        deviceId: _deviceA,
        origin: ExportOrigin.live,
        bytes: 480,
        modifiedUs: 51,
        changedUs: 52,
        sampleDigest: _digest(6),
        liveToken: 7,
      );
      expect(advanced?.toJson(), expectedAdvanced.toJson());
      oracle.put(expectedAdvanced);
      _expectIndexMatches(index, oracle, 'advanceSourceVersion');

      final uncheckpointed = index.advanceSourceVersion(
        path: path102,
        sourceBytes: 640,
      );
      final expectedUncheckpointed = _record(
        path: _norm(path102),
        fileId: 102,
        role: ExportFileRole.opus,
        identity: liveIdentity,
        sourceVersion: 3,
        sourceBytes: 640,
        deviceId: _deviceA,
        origin: ExportOrigin.live,
        bytes: 640,
        modifiedUs: 0,
        changedUs: 0,
        sampleDigest: '',
        liveToken: 7,
      );
      expect(uncheckpointed?.toJson(), expectedUncheckpointed.toJson());
      oracle.put(expectedUncheckpointed);
      _expectIndexMatches(index, oracle, 'advanceSourceVersion uncheckpointed');
      expect(
        index.advanceSourceVersion(path: renamed101, sourceBytes: 100),
        isNull,
      );
      _expectIndexMatches(
        index,
        oracle,
        'advanceSourceVersion on an absent record',
      );

      // 7. adoptResumedTake hands the record to a resumed live take.
      final resumed = index.adoptResumedTake(
        path: path102,
        liveToken: 9,
        deviceId: _deviceB,
      );
      final expectedResumed = _record(
        path: _norm(path102),
        fileId: 102,
        role: ExportFileRole.opus,
        identity: liveIdentity,
        sourceVersion: 3,
        sourceBytes: 640,
        deviceId: _deviceB,
        origin: ExportOrigin.live,
        bytes: 640,
        modifiedUs: 0,
        changedUs: 0,
        sampleDigest: '',
        liveToken: 9,
      );
      expect(resumed?.toJson(), expectedResumed.toJson());
      oracle.put(expectedResumed);
      _expectIndexMatches(index, oracle, 'adoptResumedTake');
      expect(
        index.adoptResumedTake(
          path: renamed101,
          liveToken: 10,
          deviceId: _deviceB,
        ),
        isNull,
      );
      _expectIndexMatches(index, oracle, 'adoptResumedTake on an absent record');

      // 8. renamePath moves a record; an absent source changes nothing.
      index.renamePath(path101, renamed101);
      final moved = oracle.records.remove(_norm(path101))!;
      oracle.put(_withPath(moved, _norm(renamed101)));
      _expectIndexMatches(index, oracle, 'renamePath');
      index.renamePath(absentSource, absentTarget);
      _expectIndexMatches(index, oracle, 'renamePath of an absent source');

      // 9. forget removes one record; repeating it changes nothing.
      index.forget(path100);
      oracle.records.remove(_norm(path100));
      _expectIndexMatches(index, oracle, 'forget');
      index.forget(path100);
      _expectIndexMatches(index, oracle, 'forget of an absent record');

      // 10. forgetMissingForFileId drops only missing files of that id.
      final verified103 = index.recordVerified(
        path: path103,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 5,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        bytes: 160,
        modifiedUs: 61,
        changedUs: 62,
        sampleDigest: _digest(6),
      );
      final expected103 = _record(
        path: _norm(path103),
        fileId: 103,
        role: ExportFileRole.opus,
        identity: 5,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 61,
        changedUs: 62,
        sampleDigest: _digest(6),
      );
      expect(verified103.toJson(), expected103.toJson());
      oracle.put(expected103);
      _expectIndexMatches(index, oracle, 'recordVerified second device');

      final verified102Live = index.recordVerified(
        path: path102Live,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 6,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 71,
        changedUs: 72,
        sampleDigest: _digest(7),
      );
      final expected102Live = _record(
        path: _norm(path102Live),
        fileId: 102,
        role: ExportFileRole.opus,
        identity: 6,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 71,
        changedUs: 72,
        sampleDigest: _digest(7),
      );
      expect(verified102Live.toJson(), expected102Live.toJson());
      oracle.put(expected102Live);
      // Only this file of the id exists on disk; the other two are missing.
      File(path102Live).writeAsBytesSync(List<int>.filled(160, 0x77), flush: true);
      _expectIndexMatches(index, oracle, 'recordVerified before missing sweep');

      final forgotten = index.forgetMissingForFileId(102);
      expect(forgotten, 2);
      oracle.records.remove(_norm(path102));
      oracle.records.remove(_norm(path102Wav));
      _expectIndexMatches(index, oracle, 'forgetMissingForFileId');

      // 11. pruneMissing keeps the normalized existing paths only.
      final verified104 = index.recordVerified(
        path: path104,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 7,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 81,
        changedUs: 82,
        sampleDigest: _digest(8),
      );
      final expected104 = _record(
        path: _norm(path104),
        fileId: 104,
        role: ExportFileRole.opus,
        identity: 7,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 81,
        changedUs: 82,
        sampleDigest: _digest(8),
      );
      expect(verified104.toJson(), expected104.toJson());
      oracle.put(expected104);
      final pruned = index.pruneMissing(<String>{
        renamed101,
        path103,
        '${dir.path}/./102_live.opus',
      });
      expect(pruned, 1);
      oracle.records.remove(_norm(path104));
      _expectIndexMatches(index, oracle, 'pruneMissing');

      // 12. allocateIdentity mints above every recorded identity.
      final minted = oracle.mint();
      expect(minted, 8);
      expect(index.allocateIdentity(), minted);
      _expectIndexMatches(index, oracle, 'allocateIdentity');

      // 13. replacing a record with a different device updates the device set.
      final renamedTo103 = _withPath(expected103, _norm(renamed101));
      index.renamePath(path103, renamed101);
      oracle.records.remove(_norm(path103));
      oracle.put(renamedTo103);
      _expectIndexMatches(index, oracle, 'renamePath over an existing record');

      // 14. overwriting the maximum holder with a lower identity keeps the
      // next identity above everything recorded.
      final verified105 = index.recordVerified(
        path: path105,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 20,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 91,
        changedUs: 92,
        sampleDigest: _digest(9),
      );
      final expected105High = _record(
        path: _norm(path105),
        fileId: 105,
        role: ExportFileRole.opus,
        identity: 20,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 91,
        changedUs: 92,
        sampleDigest: _digest(9),
      );
      expect(verified105.toJson(), expected105High.toJson());
      oracle.put(expected105High);
      _expectIndexMatches(index, oracle, 'recordVerified new maximum');

      final overwritten105 = index.recordVerified(
        path: path105,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 2,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        bytes: 160,
        modifiedUs: 93,
        changedUs: 94,
        sampleDigest: _digest(10),
      );
      final expected105Low = _record(
        path: _norm(path105),
        fileId: 105,
        role: ExportFileRole.opus,
        identity: 2,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 93,
        changedUs: 94,
        sampleDigest: _digest(10),
      );
      expect(overwritten105.toJson(), expected105Low.toJson());
      oracle.put(expected105Low);
      _expectIndexMatches(index, oracle, 'recordVerified overwrites the maximum');

      final afterOverwrite = oracle.mint();
      expect(afterOverwrite, 21);
      expect(index.allocateIdentity(), afterOverwrite);
      _expectIndexMatches(
        index,
        oracle,
        'allocateIdentity after overwriting the maximum holder',
      );

      // 15. moving the last record of a device to another device must drop
      // the old device from the known set.
      final movedToB = index.recordVerified(
        path: path102Live,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 6,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        bytes: 160,
        modifiedUs: 71,
        changedUs: 72,
        sampleDigest: _digest(7),
      );
      final expectedMovedToB = _record(
        path: _norm(path102Live),
        fileId: 102,
        role: ExportFileRole.opus,
        identity: 6,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 71,
        changedUs: 72,
        sampleDigest: _digest(7),
      );
      expect(movedToB.toJson(), expectedMovedToB.toJson());
      oracle.put(expectedMovedToB);
      expect(oracle.knownDeviceIds, <String>{_deviceB});
      _expectIndexMatches(index, oracle, 'recordVerified removes a device');
      expect(index.allocateIdentity(), 22);
      oracle.mint();
      _expectIndexMatches(index, oracle, 'allocateIdentity final');

      // 16. loading the persisted main document merges in-memory records.
      final mainDir = Directory(p.join(_root.path, 'load-main'))
        ..createSync(recursive: true);
      final mainFile = File(p.join(mainDir.path, 'export_provenance.json'));
      final docSource = ExportProvenanceIndex(enabled: false);
      final doc1 = docSource.recordVerified(
        path: p.join(mainDir.path, '201.opus'),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 5,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(21),
      );
      final doc2 = docSource.recordDerivative(
        path: p.join(mainDir.path, '202.wav'),
        origin: ExportOrigin.wifi,
        identity: 2,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        bytes: 1964,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(22),
      );
      final doc3 = docSource.recordVerified(
        path: p.join(mainDir.path, '203.opus'),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 4,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(23),
      );
      final preLoadPath = p.join(mainDir.path, '204.opus');
      final doc4 = docSource.recordVerified(
        path: preLoadPath,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 1,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(24),
      );
      mainFile.writeAsStringSync(
        jsonEncode(
          _document(
            nextIdentity: 2,
            records: <ExportProvenanceRecord>[doc1, doc2, doc3, doc4],
          ),
        ),
        flush: true,
      );

      final loaded = ExportProvenanceIndex(enabled: true, debugFile: mainFile);
      final preLoadRecord = loaded.recordVerified(
        path: preLoadPath,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 7,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceC,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(25),
      );
      final preLoadNext = loaded.nextIdentity;
      expect(preLoadNext, 8);
      await loaded.load();
      expect(loaded.isLoaded, isTrue);
      expect(loaded.loadFailed, isFalse);
      final loadOracle = _ProvenanceOracle()..nextIdentity = preLoadNext;
      for (final record in <ExportProvenanceRecord>[doc1, doc2, doc3, doc4]) {
        loadOracle.put(record);
      }
      loadOracle.records.putIfAbsent(
        _norm(preLoadPath),
        () => preLoadRecord,
      );
      final maxLoaded = loadOracle.maxRecordedIdentity;
      loadOracle.nextIdentity = <int>[
        2,
        maxLoaded + 1,
        preLoadNext,
        1,
      ].reduce((a, b) => a > b ? a : b);
      expect(loadOracle.nextIdentity, 8);
      _expectIndexMatches(loaded, loadOracle, 'load main document');
      await loaded.flush();
      await loaded.close();
      await ExportProvenanceIndex.debugDrainPendingWrites();

      // 17. loading from the backup when the main file is damaged.
      final backupDir = Directory(p.join(_root.path, 'load-backup'))
        ..createSync(recursive: true);
      final backupMain = File(
        p.join(backupDir.path, 'export_provenance.json'),
      );
      final backupFile = File('${backupMain.path}.bak');
      final backupSource = ExportProvenanceIndex(enabled: false);
      final backupRecord1 = backupSource.recordVerified(
        path: p.join(backupDir.path, '301.opus'),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 4,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(31),
      );
      final backupRecord2 = backupSource.recordVerified(
        path: p.join(backupDir.path, '302.opus'),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 6,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(32),
      );
      backupFile.writeAsStringSync(
        jsonEncode(
          _document(
            nextIdentity: 9,
            records: <ExportProvenanceRecord>[backupRecord1, backupRecord2],
          ),
        ),
        flush: true,
      );
      backupMain.writeAsStringSync('{damaged main', flush: true);

      final fromBackup = ExportProvenanceIndex(
        enabled: true,
        debugFile: backupMain,
      );
      await fromBackup.load();
      expect(fromBackup.isLoaded, isTrue);
      expect(fromBackup.loadFailed, isFalse);
      final backupOracle = _ProvenanceOracle()..nextIdentity = 9;
      backupOracle.put(backupRecord1);
      backupOracle.put(backupRecord2);
      expect(backupOracle.nextIdentity, 9);
      _expectIndexMatches(fromBackup, backupOracle, 'load backup document');

      final afterBackupPaths = p.join(backupDir.path, '303.opus');
      final afterBackup = fromBackup.recordVerified(
        path: afterBackupPaths,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 10,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(33),
      );
      final expectedAfterBackup = _record(
        path: _norm(afterBackupPaths),
        fileId: 303,
        role: ExportFileRole.opus,
        identity: 10,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(33),
      );
      expect(afterBackup.toJson(), expectedAfterBackup.toJson());
      backupOracle.put(expectedAfterBackup);
      expect(backupOracle.nextIdentity, 11);
      _expectIndexMatches(fromBackup, backupOracle, 'mutation after backup load');
      await fromBackup.flush();
      await fromBackup.close();
      await ExportProvenanceIndex.debugDrainPendingWrites();

      // 18. a failed load clears the table but never lowers the counter and
      // never writes over the unreadable files.
      final failedDir = Directory(p.join(_root.path, 'load-failed'))
        ..createSync(recursive: true);
      final failedMain = File(p.join(failedDir.path, 'export_provenance.json'));
      failedMain.writeAsStringSync('{not a provenance document', flush: true);
      final failed = ExportProvenanceIndex(
        enabled: true,
        debugFile: failedMain,
      );
      final preFailure = failed.recordVerified(
        path: p.join(failedDir.path, '401.opus'),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 4,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceA,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(41),
      );
      expect(failed.nextIdentity, 5);
      await failed.load();
      expect(failed.isLoaded, isTrue);
      expect(failed.loadFailed, isTrue);
      final failedOracle = _ProvenanceOracle()..nextIdentity = 5;
      _expectIndexMatches(failed, failedOracle, 'failed load');
      expect(failed.recordFor(preFailure.path), isNull);
      expect(failedMain.existsSync(), isFalse,
          reason: 'a definitely invalid index is moved aside');
      expect(File('${failedMain.path}.corrupt').existsSync(), isTrue);

      final afterFailurePath = p.join(failedDir.path, '402.opus');
      final afterFailure = failed.recordVerified(
        path: afterFailurePath,
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 9,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(42),
      );
      final expectedAfterFailure = _record(
        path: _norm(afterFailurePath),
        fileId: 402,
        role: ExportFileRole.opus,
        identity: 9,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _deviceB,
        origin: ExportOrigin.ble,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digest(42),
      );
      expect(afterFailure.toJson(), expectedAfterFailure.toJson());
      failedOracle.put(expectedAfterFailure);
      _expectIndexMatches(
        failed,
        failedOracle,
        'mutation after a failed load',
      );
      final mintedAfterFailure = failedOracle.mint();
      expect(mintedAfterFailure, 10);
      expect(failed.allocateIdentity(), mintedAfterFailure);
      _expectIndexMatches(
        failed,
        failedOracle,
        'allocation after a failed load',
      );
      await failed.flush();
      await failed.close();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(failedMain.existsSync(), isFalse,
          reason: 'a process whose index load failed never rewrites the file');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

// ── helpers ──────────────────────────────────────────────────────────────

String _norm(String path) => p.normalize(p.absolute(path));

String _digest(int seed) =>
    (seed & 0xffffffff).toRadixString(16).padLeft(32, '0');

String _ms(int microseconds) => (microseconds / 1000).toStringAsFixed(2);

void _log(String message) {
  // ignore: avoid_print
  print(message);
}

ScannedDevice _device(String id) => ScannedDevice(
      id: id,
      name: 'Recorder $id',
      rssi: -50,
    );

Future<void> _resetExportsDir() async {
  if (await _exportsDir.exists()) await _exportsDir.delete(recursive: true);
  await _exportsDir.create(recursive: true);
}

Future<void> _drain(Future<void> pending) async {
  try {
    await pending.timeout(const Duration(seconds: 2));
  } catch (_) {}
}

RecorderController _controller({
  required _FakeBle ble,
  ExportProvenanceIndex? exportProvenance,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    exportProvenance: exportProvenance,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c.autoRealtime = false;
  c
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready;
  return c;
}

Future<void> _drainAndDispose(RecorderController c, _FakeBle ble) async {
  try {
    c.dispose();
  } catch (_) {}
  try {
    await ble.close();
  } catch (_) {}
  await ExportProvenanceIndex.debugDrainPendingWrites();
}

/// One-frame 48 kHz mono 16-bit WAV recognised by the app's header parser.
Uint8List _oneFrameWav() {
  const headerBytes = 44;
  const pcmBytes = 1920;
  final data = ByteData(headerBytes + pcmBytes);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 48000, Endian.little);
  data.setUint32(28, 96000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, pcmBytes, Endian.little);
  return data.buffer.asUint8List();
}

/// The documented rank rule evaluated through the public index API.
int _oracleRank(ExportProvenanceIndex index, String path) {
  final record = index.recordFor(path);
  if (record == null) return 0;
  if (record.role == ExportFileRole.wav && record.identity >= 1) {
    final current = index.recordsForFileId(record.fileId).any(
          (other) =>
              other.role == ExportFileRole.opus &&
              other.identity == record.identity &&
              other.sourceVersion == record.sourceVersion &&
              other.sourceBytes == record.sourceBytes,
        );
    if (!current) return 0;
  }
  return record.identity;
}

/// Simulates the documented adoption slices: the device set is re-read at
/// entry and at the start of each 32-path slice, so a device change after
/// [switchAfter] adoptions stops adoption at the next slice boundary.
int _expectedAdoptedPrefix({
  required int total,
  required int switchAfter,
  required int slice,
}) {
  if (switchAfter <= 0) return 0;
  var adopted = 0;
  for (var start = 0; start < total; start += slice) {
    if (start > 0 && adopted >= switchAfter) break;
    final end = start + slice < total ? start + slice : total;
    adopted = end;
  }
  return adopted;
}

ExportProvenanceRecord _record({
  required String path,
  required int fileId,
  required ExportFileRole role,
  required int identity,
  required int sourceVersion,
  required int sourceBytes,
  required String? deviceId,
  required ExportOrigin origin,
  required int bytes,
  required int modifiedUs,
  required int changedUs,
  required String sampleDigest,
  int? liveToken,
}) =>
    ExportProvenanceRecord(
      path: path,
      fileId: fileId,
      role: role,
      identity: identity,
      sourceVersion: sourceVersion,
      sourceBytes: sourceBytes,
      deviceId: deviceId,
      origin: origin,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
      liveToken: liveToken,
    );

ExportProvenanceRecord _withPath(
  ExportProvenanceRecord record,
  String path,
) =>
    _record(
      path: path,
      fileId: record.fileId,
      role: record.role,
      identity: record.identity,
      sourceVersion: record.sourceVersion,
      sourceBytes: record.sourceBytes,
      deviceId: record.deviceId,
      origin: record.origin,
      bytes: record.bytes,
      modifiedUs: record.modifiedUs,
      changedUs: record.changedUs,
      sampleDigest: record.sampleDigest,
      liveToken: record.liveToken,
    );

Map<String, Object?> _document({
  required int nextIdentity,
  required List<ExportProvenanceRecord> records,
}) =>
    <String, Object?>{
      'version': 1,
      'updatedAt': '2026-12-28T00:00:00.000Z',
      'nextIdentity': nextIdentity,
      'records': <Object?>[for (final record in records) record.toJson()],
    };

void _expectIndexMatches(
  ExportProvenanceIndex index,
  _ProvenanceOracle oracle,
  String phase,
) {
  expect(
    () => index.debugValidateDerivedState(),
    returnsNormally,
    reason: '$phase: derived state agrees with the records',
  );
  expect(
    index.knownDeviceIds,
    oracle.knownDeviceIds,
    reason: '$phase: known device ids',
  );
  expect(
    index.nextIdentity,
    oracle.nextIdentity,
    reason: '$phase: next identity',
  );
  final ids = <int>{
    for (final record in oracle.records.values) record.fileId,
    0,
    999999,
  };
  for (final id in ids) {
    final expected = oracle.records.values
        .where((record) => record.fileId == id)
        .map((record) => record.toJson())
        .toList()
      ..sort(
        (a, b) => (a['path'] as String).compareTo(b['path'] as String),
      );
    final actual = index
        .recordsForFileId(id)
        .map((record) => record.toJson())
        .toList()
      ..sort(
        (a, b) => (a['path'] as String).compareTo(b['path'] as String),
      );
    expect(actual, expected, reason: '$phase: recordsForFileId($id)');
  }
  for (final entry in oracle.records.entries) {
    expect(
      index.recordFor(entry.key)?.toJson(),
      entry.value.toJson(),
      reason: '$phase: recordFor(${entry.key})',
    );
  }
  expect(
    index.recordFor(p.join(_root.path, 'absent-999.opus')),
    isNull,
    reason: '$phase: a path without a record',
  );
}

// ── oracle and fakes ─────────────────────────────────────────────────────

/// Independent model of the provenance table: a full recomputation after each
/// mutation that every derived lookup must agree with.
class _ProvenanceOracle {
  final Map<String, ExportProvenanceRecord> records =
      <String, ExportProvenanceRecord>{};
  int nextIdentity = 1;

  int get maxRecordedIdentity {
    var max = 0;
    for (final record in records.values) {
      if (record.identity > max) max = record.identity;
    }
    return max;
  }

  Set<String> get knownDeviceIds => <String>{
        for (final record in records.values)
          if (record.deviceId != null) record.deviceId!,
      };

  void put(ExportProvenanceRecord record) {
    records[_norm(record.path)] = record;
    if (record.identity + 1 > nextIdentity) {
      nextIdentity = record.identity + 1;
    }
  }

  int mint() {
    var next = nextIdentity;
    final maxRecorded = maxRecordedIdentity;
    if (maxRecorded + 1 > next) next = maxRecorded + 1;
    if (next < 1) next = 1;
    nextIdentity = next + 1;
    return next;
  }
}

class _SwitchingDeviceIndex extends ExportProvenanceIndex {
  _SwitchingDeviceIndex({
    required this.switchAfter,
    required this.onSwitch,
  }) : super(enabled: false);

  final int switchAfter;
  final void Function() onSwitch;
  int adoptions = 0;
  int adoptionsAfterSwitch = 0;
  bool _switched = false;

  @override
  ExportProvenanceRecord adoptLegacy({
    required String path,
    required int fileId,
    required ExportFileRole role,
    required String deviceId,
    required int bytes,
    required int modifiedUs,
    required int changedUs,
    required String sampleDigest,
  }) {
    final record = super.adoptLegacy(
      path: path,
      fileId: fileId,
      role: role,
      deviceId: deviceId,
      bytes: bytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: sampleDigest,
    );
    adoptions++;
    if (adoptions == switchAfter) {
      _switched = true;
      onSwitch();
    } else if (_switched) {
      adoptionsAfterSwitch++;
    }
    return record;
  }
}

/// Minimal `BleService` stand-in: no platform channel, no device.
class _FakeBle extends BleService {
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast();
  final StreamController<bool> _connection = StreamController<bool>.broadcast();
  final StreamController<bool> _adapterOn = StreamController<bool>.broadcast();
  final StreamController<String> _logs = StreamController<String>.broadcast();
  bool connectedFlag = true;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults =>
      const Stream<List<ScannedDevice>>.empty();

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  Stream<bool> get adapterOn => _adapterOn.stream;

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!_connection.isClosed) _connection.add(false);
  }

  Future<void> close() async {
    if (!_packets.isClosed) await _packets.close();
    if (!_connection.isClosed) await _connection.close();
    if (!_adapterOn.isClosed) await _adapterOn.close();
    if (!_logs.isClosed) await _logs.close();
  }
}
