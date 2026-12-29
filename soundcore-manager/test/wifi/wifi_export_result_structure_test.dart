// Controller-level structured Wi-Fi export results: per-file classification,
// derived headline copy, the beforeTeardown verification hook (memo, fallback,
// superseded pending hook, run cancel, verifying state) and the separation of
// the recording verdict from the network-recovery stage.

import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_FakeWifi> _wifis = <_FakeWifi>[];
final List<_SilentBle> _bles = <_SilentBle>[];
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_result_structure_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AppL10n.apply(const Locale('zh'));
    await AppSettingsStore.debugDrainPendingWrites();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    final exported = _root.exportsDir;
    if (await exported.exists()) await exported.delete(recursive: true);
    _controllers.clear();
    _wifis.clear();
    _bles.clear();
  });

  tearDown(() async {
    for (final c in _controllers) {
      try {
        c.dispose();
      } catch (_) {}
    }
    _controllers.clear();
    for (final wifi in _wifis) {
      try {
        await wifi.close();
      } catch (_) {}
    }
    _wifis.clear();
    for (final ble in _bles) {
      try {
        await ble.dispose();
      } catch (_) {}
    }
    _bles.clear();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test(
    'failures are classified per file and rejectedPaths is derived first-seen',
    () async {
      final integrityId = _newFileId();
      final conversionId = _newFileId();
      final unknownId = _newFileId();
      final binId = _newFileId();
      final foreignId = _newFileId();
      final duplicateId = _newFileId();

      final truncated = _writeFile(
        p.join(_exportsDir().path, '$integrityId.opus'),
        159,
        fill: 0x21,
      );
      final exactForConversion = _writeFile(
        p.join(_exportsDir().path, '$conversionId.opus'),
        160,
        fill: 0x22,
      );
      final unknownPath = p.join(_exportsDir().path, '$unknownId.opus');
      final binPath = _writeFile(
        p.join(_exportsDir().path, '$binId.opus.bin'),
        160,
        fill: 0x23,
      );
      final foreignPath = _writeFile(
        p.join(_exportsDir().path, '$foreignId.opus'),
        160,
        fill: 0x24,
      );
      final dupA = _writeFile(
        p.join(_exportsDir().path, 'dup-a', '$duplicateId.opus'),
        159,
        fill: 0x25,
      );
      final dupB = _writeFile(
        p.join(_exportsDir().path, 'dup-b', '$duplicateId.opus'),
        159,
        fill: 0x26,
      );

      final foreignIndex = _ForeignOwnerIndex(
        foreignPath: foreignPath,
        record: _foreignRecordFor(foreignPath),
      );
      final m = _make(
        index: foreignIndex,
        autoGenerateWav: true,
        throwOnConvert: true,
      );
      await _begin(
        m.c,
        m.wifi,
        entries: [
          _entry(integrityId),
          _entry(conversionId),
          _entry(binId),
          _entry(foreignId),
          _entry(duplicateId),
        ],
        rawPaths: [
          truncated,
          exactForConversion,
          unknownPath,
          binPath,
          foreignPath,
          dupA,
          dupB,
        ],
      );

      final paths = await m.c.continueWifiExport();
      await pumpEventQueue();

      expect(paths, [exactForConversion]);
      expect(m.c.wifiExportSavedPaths, [exactForConversion]);
      expect(m.c.wifiExportFileOutcomes, [
        WifiExportFileOutcome(
          fileName: '$integrityId.opus',
          status: WifiExportFileStatus.integrityFailed,
        ),
        WifiExportFileOutcome(
          fileName: '$conversionId.opus',
          status: WifiExportFileStatus.wavConversionFailed,
        ),
        WifiExportFileOutcome(
          fileName: '$unknownId.opus',
          status: WifiExportFileStatus.missingOrUnusable,
        ),
        WifiExportFileOutcome(
          fileName: '$binId.opus.bin',
          status: WifiExportFileStatus.missingOrUnusable,
        ),
        WifiExportFileOutcome(
          fileName: '$foreignId.opus',
          status: WifiExportFileStatus.ownershipUnconfirmed,
        ),
        WifiExportFileOutcome(
          fileName: '$duplicateId.opus',
          status: WifiExportFileStatus.integrityFailed,
        ),
      ]);
      expect(m.c.wifiExportRejectedPaths, [
        for (final o in m.c.wifiExportFileOutcomes) o.fileName,
      ]);
      expect(m.c.wifiExportRejectedPaths, [
        '$integrityId.opus',
        '$conversionId.opus',
        '$unknownId.opus',
        '$binId.opus.bin',
        '$foreignId.opus',
        '$duplicateId.opus',
      ], reason: 'raw-path order, first-seen, duplicate basenames once');
      expect(m.c.wifiExportResultSummary.attemptedCount, 5);
      expect(m.c.wifiExportResultSummary.savedCount, 1);
      expect(
        m.c.wifiExportResultSummary.counts,
        const <WifiExportFileStatus, int>{
          WifiExportFileStatus.integrityFailed: 2,
          WifiExportFileStatus.wavConversionFailed: 1,
          WifiExportFileStatus.missingOrUnusable: 2,
          WifiExportFileStatus.ownershipUnconfirmed: 1,
        },
      );
    },
  );

  test(
    'headline never says integrity failed without an integrityFailed file',
    () async {
      const integrityCopy = '未通过完整性校验';

      Future<void> expectHeadline({
        required List<OfflineFileEntry> entries,
        required List<String> rawPaths,
        required String expectedText,
        required UserMessage expectedToken,
        required List<WifiExportFileOutcome> expectedOutcomes,
        required List<String> expectedSaved,
        bool autoGenerateWav = false,
        bool throwOnConvert = false,
        ExportProvenanceIndex? index,
        bool allowIntegrityWording = false,
      }) async {
        final m = _make(
          index: index,
          autoGenerateWav: autoGenerateWav,
          throwOnConvert: throwOnConvert,
        );
        await _begin(m.c, m.wifi, entries: entries, rawPaths: rawPaths);
        final paths = await m.c.continueWifiExport();
        await pumpEventQueue();
        expect(paths, expectedSaved);
        expect(m.c.errorMessage, expectedText);
        expect(m.c.exportProgress.error, expectedText);
        if (!allowIntegrityWording) {
          expect(m.c.errorMessage, isNot(contains(integrityCopy)));
          expect(m.c.exportProgress.error, isNot(contains(integrityCopy)));
        }
        expect(m.c.wifiExportFileOutcomes, expectedOutcomes);
        expect(m.c.wifiExportSavedPaths, expectedSaved);
        expect(
          identical(m.c.wifiExportResultSummary.errorToken, expectedToken),
          isTrue,
          reason:
              'expected ${expectedToken.key}, '
              'got ${m.c.wifiExportResultSummary.errorToken?.key}',
        );
      }

      // .opus.bin only: missingOrUnusable, never the integrity wording.
      final binOnlyId = _newFileId();
      final binOnlyPath = _writeFile(
        p.join(_exportsDir().path, '$binOnlyId.opus.bin'),
        160,
        fill: 0x31,
      );
      await expectHeadline(
        entries: [_entry(binOnlyId)],
        rawPaths: [binOnlyPath],
        expectedText: '文件未能保存到本机，请重新导出。',
        expectedToken: M.exportMissingOrUnusable,
        expectedOutcomes: [
          WifiExportFileOutcome(
            fileName: '$binOnlyId.opus.bin',
            status: WifiExportFileStatus.missingOrUnusable,
          ),
        ],
        expectedSaved: const [],
      );

      // .opus.bin + one saved file: the same missingOrUnusable headline.
      final binMixedId = _newFileId();
      final opusMixedId = _newFileId();
      final binMixedPath = _writeFile(
        p.join(_exportsDir().path, '$binMixedId.opus.bin'),
        160,
        fill: 0x32,
      );
      final opusMixedPath = _writeFile(
        p.join(_exportsDir().path, '$opusMixedId.opus'),
        160,
        fill: 0x33,
      );
      await expectHeadline(
        entries: [_entry(binMixedId), _entry(opusMixedId)],
        rawPaths: [binMixedPath, opusMixedPath],
        expectedText: '文件未能保存到本机，请重新导出。',
        expectedToken: M.exportMissingOrUnusable,
        expectedOutcomes: [
          WifiExportFileOutcome(
            fileName: '$binMixedId.opus.bin',
            status: WifiExportFileStatus.missingOrUnusable,
          ),
        ],
        expectedSaved: [opusMixedPath],
      );

      // Ownership only: neutral ownership copy, no integrity wording.
      final ownershipId = _newFileId();
      final ownershipPath = _writeFile(
        p.join(_exportsDir().path, '$ownershipId.opus'),
        160,
        fill: 0x34,
      );
      final ownershipIndex = _ForeignOwnerIndex(
        foreignPath: ownershipPath,
        record: _foreignRecordFor(ownershipPath),
      );
      await expectHeadline(
        entries: [_entry(ownershipId)],
        rawPaths: [ownershipPath],
        expectedText: '未能确认导出文件的归属，请先检查本地录音库。',
        expectedToken: M.exportOwnershipUnconfirmed,
        expectedOutcomes: [
          WifiExportFileOutcome(
            fileName: '$ownershipId.opus',
            status: WifiExportFileStatus.ownershipUnconfirmed,
          ),
        ],
        expectedSaved: const [],
        index: ownershipIndex,
      );

      // WAV conversion failure only: the raw .opus is saved.
      final wavOnlyId = _newFileId();
      final wavOnlyPath = _writeFile(
        p.join(_exportsDir().path, '$wavOnlyId.opus'),
        160,
        fill: 0x35,
      );
      await expectHeadline(
        entries: [_entry(wavOnlyId)],
        rawPaths: [wavOnlyPath],
        expectedText: 'WAV 转码失败，请重新导出。',
        expectedToken: M.exportWavConversionFailed,
        expectedOutcomes: [
          WifiExportFileOutcome(
            fileName: '$wavOnlyId.opus',
            status: WifiExportFileStatus.wavConversionFailed,
          ),
        ],
        expectedSaved: [wavOnlyPath],
        autoGenerateWav: true,
        throwOnConvert: true,
      );

      // WAV conversion failure + missing file: missingOrUnusable wins over WAV.
      final wavMixedId = _newFileId();
      final missingMixedId = _newFileId();
      final wavMixedPath = _writeFile(
        p.join(_exportsDir().path, '$wavMixedId.opus'),
        160,
        fill: 0x36,
      );
      final missingMixedPath = _writeFile(
        p.join(_exportsDir().path, '$missingMixedId.opus.bin'),
        160,
        fill: 0x37,
      );
      await expectHeadline(
        entries: [_entry(wavMixedId), _entry(missingMixedId)],
        rawPaths: [wavMixedPath, missingMixedPath],
        expectedText: '文件未能保存到本机，请重新导出。',
        expectedToken: M.exportMissingOrUnusable,
        expectedOutcomes: [
          WifiExportFileOutcome(
            fileName: '$wavMixedId.opus',
            status: WifiExportFileStatus.wavConversionFailed,
          ),
          WifiExportFileOutcome(
            fileName: '$missingMixedId.opus.bin',
            status: WifiExportFileStatus.missingOrUnusable,
          ),
        ],
        expectedSaved: [wavMixedPath],
        autoGenerateWav: true,
        throwOnConvert: true,
      );

      // Integrity failure + WAV conversion failure: the partial WAV token.
      final partialWavId = _newFileId();
      final partialIntegrityId = _newFileId();
      final partialWavPath = _writeFile(
        p.join(_exportsDir().path, '$partialWavId.opus'),
        160,
        fill: 0x38,
      );
      final partialIntegrityPath = _writeFile(
        p.join(_exportsDir().path, '$partialIntegrityId.opus'),
        159,
        fill: 0x39,
      );
      await expectHeadline(
        entries: [_entry(partialWavId), _entry(partialIntegrityId)],
        rawPaths: [partialWavPath, partialIntegrityPath],
        expectedText: 'WAV 转码失败，部分文件未通过完整性校验，请重新导出。',
        expectedToken: M.exportWavConversionPartial,
        expectedOutcomes: [
          WifiExportFileOutcome(
            fileName: '$partialWavId.opus',
            status: WifiExportFileStatus.wavConversionFailed,
          ),
          WifiExportFileOutcome(
            fileName: '$partialIntegrityId.opus',
            status: WifiExportFileStatus.integrityFailed,
          ),
        ],
        expectedSaved: [partialWavPath],
        autoGenerateWav: true,
        throwOnConvert: true,
        allowIntegrityWording: true,
      );

      // Integrity failure only.
      final integrityOnlyId = _newFileId();
      final integrityOnlyPath = _writeFile(
        p.join(_exportsDir().path, '$integrityOnlyId.opus'),
        159,
        fill: 0x3a,
      );
      await expectHeadline(
        entries: [_entry(integrityOnlyId)],
        rawPaths: [integrityOnlyPath],
        expectedText: '未通过完整性校验，请重新导出。',
        expectedToken: M.exportIntegrityFailed,
        expectedOutcomes: [
          WifiExportFileOutcome(
            fileName: '$integrityOnlyId.opus',
            status: WifiExportFileStatus.integrityFailed,
          ),
        ],
        expectedSaved: const [],
        allowIntegrityWording: true,
      );

      // No diagnostics at all with targets present: the no-usable-files token.
      final emptyResultId = _newFileId();
      await expectHeadline(
        entries: [_entry(emptyResultId)],
        rawPaths: const [],
        expectedText: '没有可用的导出文件，请重试',
        expectedToken: M.exportNoUsableFiles,
        expectedOutcomes: const [],
        expectedSaved: const [],
      );
    },
  );

  test('memo: hook result is reused after return', () async {
    final savedId = _newFileId();
    final binId = _newFileId();
    final truncatedId = _newFileId();
    final savedPath = _writeFile(
      p.join(_exportsDir().path, '$savedId.opus'),
      160,
      fill: 0x41,
    );
    final binPath = _writeFile(
      p.join(_exportsDir().path, '$binId.opus.bin'),
      160,
      fill: 0x42,
    );
    final truncatedPath = _writeFile(
      p.join(_exportsDir().path, '$truncatedId.opus'),
      159,
      fill: 0x43,
    );

    final m = _make(autoGenerateWav: true, throwOnConvert: true);
    ({bool verified, List<String> saved, List<WifiExportFileOutcome> outcomes})?
    captured;
    m.wifi.afterHook = () {
      captured = (
        verified: m.c.wifiExportVerified,
        saved: List<String>.of(m.c.wifiExportSavedPaths),
        outcomes: List<WifiExportFileOutcome>.of(m.c.wifiExportFileOutcomes),
      );
    };
    await _begin(
      m.c,
      m.wifi,
      entries: [_entry(savedId), _entry(binId), _entry(truncatedId)],
      rawPaths: [savedPath, binPath, truncatedPath],
    );
    final passesBefore = m.c.wifiExportVerificationPassCountForTesting;

    final paths = await m.c.continueWifiExport();
    await pumpEventQueue();

    expect(
      m.wifi.sawBeforeTeardown,
      isTrue,
      reason: 'the controller passes a beforeTeardown hook to the service',
    );
    final capture = captured;
    expect(
      capture,
      isNotNull,
      reason: 'the hook completed before the service returned',
    );
    expect(capture!.verified, isTrue);
    expect(capture.saved, [savedPath]);
    expect(capture.outcomes, [
      WifiExportFileOutcome(
        fileName: '$binId.opus.bin',
        status: WifiExportFileStatus.missingOrUnusable,
      ),
      WifiExportFileOutcome(
        fileName: '$truncatedId.opus',
        status: WifiExportFileStatus.integrityFailed,
      ),
    ]);
    expect(
      m.c.wifiExportVerificationPassCountForTesting - passesBefore,
      1,
      reason: 'the post-return code reuses the memo instead of verifying again',
    );
    expect(paths, [savedPath]);
    expect(m.c.wifiExportSavedPaths, [savedPath]);
    expect(m.c.wifiExportFileOutcomes, [
      WifiExportFileOutcome(
        fileName: '$savedId.opus',
        status: WifiExportFileStatus.wavConversionFailed,
      ),
      WifiExportFileOutcome(
        fileName: '$binId.opus.bin',
        status: WifiExportFileStatus.missingOrUnusable,
      ),
      WifiExportFileOutcome(
        fileName: '$truncatedId.opus',
        status: WifiExportFileStatus.integrityFailed,
      ),
    ]);
    expect(m.c.wifiExportRejectedPaths, [
      for (final o in m.c.wifiExportFileOutcomes) o.fileName,
    ]);
  });

  test('fallback verifies when the service never calls the hook', () async {
    final savedId = _newFileId();
    final truncatedId = _newFileId();
    final savedPath = _writeFile(
      p.join(_exportsDir().path, '$savedId.opus'),
      160,
      fill: 0x51,
    );
    final truncatedPath = _writeFile(
      p.join(_exportsDir().path, '$truncatedId.opus'),
      159,
      fill: 0x52,
    );

    final m = _make();
    m.wifi.callHook = false;
    await _begin(
      m.c,
      m.wifi,
      entries: [_entry(savedId), _entry(truncatedId)],
      rawPaths: [savedPath, truncatedPath],
    );
    final passesBefore = m.c.wifiExportVerificationPassCountForTesting;

    final paths = await m.c.continueWifiExport();
    await pumpEventQueue();

    expect(
      m.wifi.sawBeforeTeardown,
      isTrue,
      reason: 'the controller passes a beforeTeardown hook to the service',
    );
    expect(m.c.wifiExportVerificationPassCountForTesting - passesBefore, 1);
    expect(paths, [savedPath]);
    expect(m.c.wifiExportVerified, isTrue);
    expect(m.c.wifiExportSavedPaths, [savedPath]);
    expect(m.c.wifiExportFileOutcomes, [
      WifiExportFileOutcome(
        fileName: '$truncatedId.opus',
        status: WifiExportFileStatus.integrityFailed,
      ),
    ]);
    expect(m.c.wifiExportRejectedPaths, ['$truncatedId.opus']);
  });

  test('a hook still pending when the service returns is superseded or reused, never published twice', () async {
    final firstId = _newFileId();
    final secondId = _newFileId();
    final firstPath = _writeFile(
      p.join(_exportsDir().path, '$firstId.opus'),
      160,
      fill: 0x61,
    );
    final secondPath = _writeFile(
      p.join(_exportsDir().path, '$secondId.opus'),
      160,
      fill: 0x62,
    );

    final index = ExportProvenanceIndex(enabled: false);
    final m = _make(index: index);
    m.wifi.awaitHook = false;
    await _begin(
      m.c,
      m.wifi,
      entries: [_entry(firstId), _entry(secondId)],
      rawPaths: [firstPath, secondPath],
    );
    final passesBefore = m.c.wifiExportVerificationPassCountForTesting;

    final paths = await m.c.continueWifiExport();
    // Capture both published lists the moment the run returns, before any
    // further event-loop turn: the abandoned hook may still complete while
    // the event queue is pumped below, and a late re-publish must show up as
    // a different list object.
    final savedBefore = m.c.wifiExportSavedPaths;
    final outcomesBefore = m.c.wifiExportFileOutcomes;

    expect(
      m.wifi.sawBeforeTeardown,
      isTrue,
      reason: 'the controller passes a beforeTeardown hook to the service',
    );
    expect(paths, [firstPath, secondPath]);
    expect(m.c.wifiExportVerified, isTrue);
    expect(m.c.wifiExportSavedPaths, [firstPath, secondPath]);
    expect(m.c.wifiExportFileOutcomes, isEmpty);

    final passes = m.c.wifiExportVerificationPassCountForTesting - passesBefore;
    expect(
      passes == 1 || passes == 2,
      isTrue,
      reason:
          'verification runs once when the hook won and the fallback reused '
          'its memo, or twice when the fallback superseded the abandoned '
          'hook; got $passes',
    );

    final recordsBefore = <String, ExportProvenanceRecord>{};
    for (final path in paths) {
      final record = index.recordFor(path);
      expect(record, isNotNull, reason: 'the verified download is recorded');
      expect(record!.identity, greaterThan(0));
      recordsBefore[path] = record;
    }

    // Pump the event queue (>= 20 turns): the abandoned hook must neither
    // re-publish the lists nor run another verification pass.
    await pumpEventQueue();
    expect(
      identical(m.c.wifiExportSavedPaths, savedBefore),
      isTrue,
      reason: 'no late re-publish of the saved paths',
    );
    expect(
      identical(m.c.wifiExportFileOutcomes, outcomesBefore),
      isTrue,
      reason: 'no late re-publish of the outcomes',
    );
    expect(
      m.c.wifiExportVerificationPassCountForTesting - passesBefore,
      passes,
      reason: 'the abandoned hook runs no further verification pass',
    );

    // Let the abandoned hook finish every path it had in flight, then check
    // again: it still must not re-publish or verify anything.
    for (var turn = 0; turn < 25; turn++) {
      await Future<void>.delayed(Duration.zero);
    }
    final pendingHook = m.wifi.pendingHook;
    if (pendingHook != null) await pendingHook;
    await pumpEventQueue();

    expect(
      identical(m.c.wifiExportSavedPaths, savedBefore),
      isTrue,
      reason: 'no late re-publish of the saved paths after the hook finished',
    );
    expect(
      identical(m.c.wifiExportFileOutcomes, outcomesBefore),
      isTrue,
      reason: 'no late re-publish of the outcomes after the hook finished',
    );
    expect(
      m.c.wifiExportVerificationPassCountForTesting - passesBefore,
      passes,
      reason: 'the abandoned hook runs no further verification pass',
    );
    for (final path in paths) {
      final record = index.recordFor(path);
      expect(record, isNotNull);
      expect(
        record!.identity,
        recordsBefore[path]!.identity,
        reason: 'the recorded identity is stable for $path',
      );
      expect(
        record.sourceVersion,
        recordsBefore[path]!.sourceVersion,
        reason: 'the recorded source version is stable for $path',
      );
      expect(record.deviceId, 'dev-a');
    }
  });

  test('late hook after a run cancel is discarded', () async {
    final id = _newFileId();
    final path = _writeFile(
      p.join(_exportsDir().path, '$id.opus'),
      160,
      fill: 0x71,
    );

    final m = _make();
    m.wifi.hookPause = Completer<void>();
    await _begin(m.c, m.wifi, entries: [_entry(id)], rawPaths: [path]);

    final pending = m.c.continueWifiExport();
    await Future.any<void>([m.wifi.hookEntered.future, pending.then((_) {})]);
    try {
      expect(
        m.wifi.sawBeforeTeardown,
        isTrue,
        reason: 'the controller passes a beforeTeardown hook so the run can be cancelled mid-hook',
      );
      await m.c.cancelWifiExport();
    } finally {
      final pause = m.wifi.hookPause;
      if (pause != null && !pause.isCompleted) pause.complete();
    }
    await pending;
    await pumpEventQueue();

    expect(m.c.wifiExportVerified, isFalse);
    expect(m.c.wifiExportSavedPaths, isEmpty);
    expect(m.c.wifiExportRejectedPaths, isEmpty);
    expect(m.c.wifiExportFileOutcomes, isEmpty);
    expect(
      m.c.wifiExportVerificationPassCountForTesting,
      0,
      reason: 'the late hook returns at its run boundary without verifying or publishing',
    );
  });

  test('raw done while the hook is pending sets verifyingIntegrity', () async {
    final id = _newFileId();
    final path = _writeFile(
      p.join(_exportsDir().path, '$id.opus'),
      160,
      fill: 0x81,
    );

    final m = _make();
    m.wifi.hookPause = Completer<void>();
    await _begin(m.c, m.wifi, entries: [_entry(id)], rawPaths: [path]);

    final pending = m.c.continueWifiExport();
    try {
      await Future.any<void>([m.wifi.hookEntered.future, pending.then((_) {})]);
      await pumpEventQueue();

      expect(m.c.exportProgress.phase, ExportPhase.done);
      expect(
        m.c.wifiExportVerified,
        isFalse,
        reason:
            'the raw done snapshot is not verified while the hook is pending',
      );
      expect(m.c.wifiExportVerifying, isTrue);
      expect(m.c.exportProgress.verifyingIntegrity, isTrue);
      expect(m.c.wifiExportResultSummary.kind, WifiExportResultKind.none);
      expect(
        m.wifi.sawBeforeTeardown,
        isTrue,
        reason: 'the controller passes a beforeTeardown hook to the service',
      );
    } finally {
      final pause = m.wifi.hookPause;
      if (pause != null && !pause.isCompleted) pause.complete();
    }
    final paths = await pending;
    await pumpEventQueue();

    expect(m.c.wifiExportVerified, isTrue);
    expect(m.c.wifiExportVerifying, isFalse);
    expect(m.c.exportProgress.verifyingIntegrity, isFalse);
    expect(paths, [path]);
    expect(m.c.wifiExportSavedPaths, [path]);
    expect(m.c.wifiExportFileOutcomes, isEmpty);
  });

  test('recording result and network stage stay separate', () async {
    // All saved + final attention.
    final savedId = _newFileId();
    final savedPath = _writeFile(
      p.join(_exportsDir().path, '$savedId.opus'),
      160,
      fill: 0x91,
    );
    final saved = _make();
    saved.wifi.finalStage = WifiAutoJoinStage.attention;
    await _begin(
      saved.c,
      saved.wifi,
      entries: [_entry(savedId)],
      rawPaths: [savedPath],
    );
    await saved.c.continueWifiExport();
    await pumpEventQueue();

    expect(saved.c.wifiExportResultSummary.kind, WifiExportResultKind.allSaved);
    expect(saved.c.wifiExportResultSummary.errorToken, isNull);
    expect(saved.c.wifiExportResultSummary.resultPhase, ExportPhase.done);
    expect(
      saved.c.wifiExportResultSummary.networkStage,
      WifiAutoJoinStage.attention,
    );
    expect(saved.c.exportProgress.phase, ExportPhase.done);
    expect(saved.c.exportProgress.autoJoinStage, WifiAutoJoinStage.attention);
    expect(saved.c.exportProgress.error, isNull);
    expect(saved.c.errorMessage, isNull);

    // All failed + final attention.
    final failedId = _newFileId();
    final failedPath = _writeFile(
      p.join(_exportsDir().path, '$failedId.opus.bin'),
      160,
      fill: 0x92,
    );
    final failed = _make();
    failed.wifi.finalStage = WifiAutoJoinStage.attention;
    await _begin(
      failed.c,
      failed.wifi,
      entries: [_entry(failedId)],
      rawPaths: [failedPath],
    );
    await failed.c.continueWifiExport();
    await pumpEventQueue();

    final l = AppL10n.current;
    final summary = failed.c.wifiExportResultSummary;
    expect(summary.kind, WifiExportResultKind.failed);
    expect(identical(summary.errorToken, M.exportMissingOrUnusable), isTrue);
    expect(summary.resultPhase, ExportPhase.error);
    expect(summary.networkStage, WifiAutoJoinStage.attention);
    expect(failed.c.exportProgress.phase, ExportPhase.error);
    expect(failed.c.exportProgress.autoJoinStage, WifiAutoJoinStage.attention);
    expect(failed.c.exportProgress.error, '文件未能保存到本机，请重新导出。');
    expect(failed.c.errorMessage, '文件未能保存到本机，请重新导出。');
    for (final copy in <String?>[
      failed.c.exportProgress.error,
      failed.c.errorMessage,
    ]) {
      expect(copy, isNot(contains(l.wifiSheetNetworkAttention)));
      expect(copy, isNot(contains(l.wifiSheetNetworkAttentionRestore)));
    }
  });
}

// ── harness ──────────────────────────────────────────────────────────────

({RecorderController c, _FakeWifi wifi, ExportProvenanceIndex index}) _make({
  ExportProvenanceIndex? index,
  bool autoGenerateWav = false,
  bool throwOnConvert = false,
}) {
  final wifi = _FakeWifi();
  _wifis.add(wifi);
  final ble = _SilentBle();
  _bles.add(ble);
  final idx = index ?? ExportProvenanceIndex(enabled: false);
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi: wifi,
    exportProvenance: idx,
    audioProfileSink: (_) async {},
    wavConverter: throwOnConvert
        ? (_) async => throw StateError('no WAV on this host')
        : (path) async => path,
  );
  _controllers.add(c);
  c
    ..autoRealtime = false
    ..autoGenerateWav = autoGenerateWav
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready
    ..activeDevice = _device('dev-a')
    ..lastKnownDevice = _device('dev-a');
  return (c: c, wifi: wifi, index: idx);
}

Future<void> _begin(
  RecorderController c,
  _FakeWifi wifi, {
  required List<OfflineFileEntry> entries,
  required List<String> rawPaths,
}) async {
  c.files = entries;
  wifi.rawPaths = rawPaths;
  final ep = await c.beginWifiExport();
  expect(ep, isNotNull, reason: 'the fake SoftAP opens an endpoint');
  await pumpEventQueue();
}

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

OfflineFileEntry _entry(int id) => OfflineFileEntry(fileId: id, sizeBytes: 20);

Directory _exportsDir() => _root.exportsDir..createSync(recursive: true);

String _writeFile(String path, int bytes, {int fill = 0x11}) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(List<int>.filled(bytes, fill));
  return path;
}

ExportProvenanceRecord _foreignRecordFor(String path) {
  final length = File(path).lengthSync();
  final fingerprint = LocalFileFingerprint.capture(
    path,
    expectedLength: length,
  )!;
  return ExportProvenanceRecord(
    path: p.normalize(p.absolute(path)),
    fileId: ExportCatalog.fileIdFromPath(path) ?? 0,
    role: path.endsWith('.wav') ? ExportFileRole.wav : ExportFileRole.opus,
    identity: 1,
    sourceVersion: 1,
    sourceBytes: length,
    deviceId: 'dev-other',
    origin: ExportOrigin.wifi,
    bytes: length,
    modifiedUs: fingerprint.modifiedUs,
    changedUs: fingerprint.changedUs,
    sampleDigest: fingerprint.sampleDigest,
    liveToken: null,
  );
}

class _ForeignOwnerIndex extends ExportProvenanceIndex {
  _ForeignOwnerIndex({
    required String foreignPath,
    required ExportProvenanceRecord record,
  }) : _foreignPath = p.normalize(p.absolute(foreignPath)),
       _foreignRecord = record,
       super(enabled: false);

  final String _foreignPath;
  final ExportProvenanceRecord _foreignRecord;

  @override
  ExportProvenanceRecord? recordFor(String path) =>
      p.normalize(p.absolute(path)) == _foreignPath
      ? _foreignRecord
      : super.recordFor(path);
}

class _SilentBle extends FakeBleServiceBase {
  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

class _FakeWifi extends WifiExportService {
  _FakeWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final WifiEndpoint endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();

  List<String> rawPaths = const [];
  bool callHook = true;
  bool awaitHook = true;
  Completer<void>? hookPause;
  bool emitRawDone = true;
  WifiAutoJoinStage? finalStage;
  void Function()? afterHook;

  bool sawBeforeTeardown = false;
  bool hookInvoked = false;
  Future<void>? pendingHook;
  final Completer<void> hookEntered = Completer<void>();

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  void _emit(ExportProgress p) {
    if (!_progress.isClosed) _progress.add(p);
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    _emit(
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

  Future<List<String>> _serve(BeforeTeardownHook? beforeTeardown) async {
    sawBeforeTeardown = beforeTeardown != null;
    if (emitRawDone) {
      _emit(
        const ExportProgress(phase: ExportPhase.done, message: '导出完成但没有完整文件'),
      );
    }
    if (beforeTeardown != null && callHook) {
      if (!hookEntered.isCompleted) hookEntered.complete();
      final pause = hookPause;
      if (pause != null) await pause.future;
      hookInvoked = true;
      if (awaitHook) {
        await beforeTeardown(rawPaths);
        afterHook?.call();
      } else {
        final hookFuture = beforeTeardown(rawPaths);
        pendingHook = hookFuture;
        unawaited(hookFuture);
      }
    }
    final stage = finalStage;
    if (stage != null) {
      _emit(
        ExportProgress(
          phase: ExportPhase.done,
          message: '导出完成',
          autoJoinStage: stage,
        ),
      );
      // Let the controller receive the terminal stage snapshot before the
      // transfer returns.
      await Future<void>.delayed(Duration.zero);
    }
    return rawPaths;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) => _serve(beforeTeardown);

  @override
  Future<List<String>> continuePendingBatch({
    BeforeTeardownHook? beforeTeardown,
  }) => _serve(beforeTeardown);

  @override
  Future<List<String>> continuePendingBatchTo(
    WifiEndpoint endpoint, {
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) => _serve(beforeTeardown);

  @override
  Future<void> cancel() async {
    _emit(const ExportProgress(phase: ExportPhase.idle, message: '已取消导出'));
  }

  Future<void> close() async {
    if (!_progress.isClosed) await _progress.close();
  }
}
