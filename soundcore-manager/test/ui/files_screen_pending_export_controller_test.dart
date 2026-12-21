// Regression tests for the pending Wi-Fi export resume entry in the state
// layer: a pending resume must be refused while the controller is busy
// preparing another export, a discard must clear the persisted plan promptly
// even while the shared encryption handshake is still pending, and a stale
// resume must never open the SoftAP or overwrite a newer owner's state.
//
// The widget flow is exercised through the real Files screen banner.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/notification_isolation.dart';

const _bannerKey = 'files-pending-export-banner';
const _continueKey = 'files-pending-export-continue';
const _discardKey = 'files-pending-export-discard';
const _cancelKey = 'files-pending-export-cancel';
const _errorKey = 'files-pending-export-error';
const _filesErrorKey = 'files-error-banner';

late AppTestRoot _root;
late _PendingWifi _wifi;
late _PendingBle _ble;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  setUpAll(() async {
    _root = await installAppTestRoot('pending_export_controller_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    for (final path in [
      _root.settingsFile.path,
      '${_root.settingsFile.path}.tmp',
      '${_root.settingsFile.path}.legacy.bak',
      '${_root.settingsFile.path}.corrupt.bak',
    ]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
    _wifi = _PendingWifi();
    _ble = _PendingBle();
  });

  tearDown(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    await _wifi.close();
    await _ble.dispose();
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
  });

  _PendingController makeController({bool encryptReady = true}) {
    final c = _PendingController(ble: _ble, wifi: _wifi);
    c
      ..connected = true
      ..encryptReady = encryptReady
      ..bound = true
      ..autoRealtime = false
      ..phase = AppPhase.ready;
    addTearDown(c.dispose);
    return c;
  }

  WifiExportPlan planFor(int fileId, [int payloadBytes = 160]) =>
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: [
          WifiExportPlanItem(fileId: fileId, payloadBytes: payloadBytes),
        ],
      );

  Future<String> writeTarget(int fileId, [int bytes = 160]) async {
    await _root.exportsDir.create(recursive: true);
    final file = File('${_root.exportsDir.path}/$fileId.opus');
    await file.writeAsBytes(List<int>.filled(bytes, 7), flush: true);
    return file.path;
  }

  test(
    'a pending resume is refused while the controller is busy preparing an '
    'export',
    () async {
      final c = makeController();
      final id = 1784923001;
      _wifi.nextPlan = planFor(id);
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);

      // The exact state the export entry publishes before it opens the SoftAP:
      // busy, while exportProgress is still the previous idle value.
      c
        ..phase = AppPhase.busy
        ..statusMessage = '正在准备下载…';
      c.notifyListeners();
      expect(c.isWifiExportSession, isFalse);
      expect(c.isExporting, isFalse);
      final journalReads = _wifi.pendingBatchCalls;

      await c.continuePendingWifiExport();

      expect(
        _wifi.openCalls,
        0,
        reason: 'a refused entry must not open a second SoftAP session',
      );
      expect(
        _wifi.pendingBatchCalls,
        journalReads,
        reason: 'a refused entry must not read the resume journal',
      );
      expect(c.phase, AppPhase.busy, reason: 'a refusal leaves state untouched');
      expect(c.statusMessage, '正在准备下载…');
      expect(c.exportProgress.phase, ExportPhase.idle);
      expect(c.hasPendingWifiExport, isTrue);
    },
  );

  test(
    'a pending resume is refused while a fresh export is in its preparation '
    'window',
    () async {
      final c = makeController();
      final id = 1784923101;
      c.files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
      _wifi.nextPlan = planFor(id);
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);

      // beginWifiExport flips to busy synchronously and only then awaits the
      // encrypt session / settings / SoftAP startup, so this window has no
      // export progress yet.
      final begin = c.beginWifiExport();
      expect(c.phase, AppPhase.busy);
      expect(
        c.isWifiExportSession,
        isFalse,
        reason: 'this window publishes no export progress yet',
      );
      expect(c.isExporting, isFalse);
      final journalReads = _wifi.pendingBatchCalls;

      final resume = c.continuePendingWifiExport();
      await begin;
      await resume;

      expect(
        _wifi.openCalls,
        1,
        reason: 'the pending resume must not open a second SoftAP while the '
            'fresh export owns the link',
      );
      expect(
        _wifi.pendingBatchCalls,
        journalReads,
        reason: 'the resume entry must refuse before touching the journal',
      );
    },
  );

  test(
    'a pending resume is refused after a failed handshake restores ready '
    'during the fresh export preparation window',
    () async {
      final c = makeController(encryptReady: false);
      _ble.encryptNotifyError = StateError('key exchange failed');
      final id = 1784923102;
      c.files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
      _wifi.nextPlan = planFor(id);
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);
      final journalReads = _wifi.pendingBatchCalls;

      Future<void>? resume;
      var handshakeRestoredReady = false;
      c.addListener(() {
        if (resume == null && c.phase == AppPhase.ready) {
          handshakeRestoredReady = true;
          // The failed handshake publishes ready while beginWifiExport still
          // owns the preparation window (settings / SoftAP have not run yet).
          resume = c.continuePendingWifiExport();
        }
      });

      final ep = await c.beginWifiExport();

      expect(ep, isNotNull);
      expect(
        handshakeRestoredReady,
        isTrue,
        reason: 'the failed handshake must publish ready inside the '
            'preparation window',
      );
      await resume;
      expect(
        _wifi.openCalls,
        1,
        reason: 'the pending resume must not open a second SoftAP while the '
            'fresh export is still preparing',
      );
      expect(
        _wifi.pendingBatchCalls,
        journalReads,
        reason: 'the resume entry must refuse before touching the journal',
      );
      expect(c.statusMessage, '请连接 Wi‑Fi「WiFi-test」，然后点「继续导出」');
    },
  );

  testWidgets(
    'the pending banner cannot continue while the controller prepares another '
    'export',
    (tester) async {
      final c = _BusyPendingController();
      addTearDown(c.dispose);
      await _pumpFiles(tester, c);
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
      expect(
        _actionEnabled(tester, _continueKey),
        isTrue,
        reason: 'the same pending state is actionable while nothing else runs',
      );

      c
        ..phase = AppPhase.busy
        ..statusMessage = '正在准备下载…'
        ..notifyListeners();
      await tester.pump();

      expect(
        _actionEnabled(tester, _continueKey),
        isFalse,
        reason: 'the fresh export owns the link while it prepares the SoftAP; '
            'continuing the pending plan here would open a second session',
      );
      expect(
        _actionEnabled(tester, _discardKey),
        isTrue,
        reason: 'a working exit must stay available',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'discard while continue waits on the encryption handshake clears the plan '
    'promptly and the stale continue never opens SoftAP',
    (tester) async {
      const id = 1784924001;
      _wifi.nextPlan = planFor(id);
      final c = makeController(encryptReady: false);
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);
      await _pumpFiles(tester, c);

      final continuePendingCall = _wifi.pendingBatchCalls + 1;
      await _tapAction(tester, _continueKey);
      await _pumpRealUntil(
        tester,
        () =>
            _wifi.pendingBatchCalls >= continuePendingCall &&
            _ble.writeCalls >= 1 &&
            c.phase == AppPhase.busy,
        reason: 'continue entered the encryption handshake await',
      );
      await tester.pump();
      expect(find.text('正在准备继续导出…'), findsOneWidget);
      expect(_actionPresent(tester, _cancelKey), isFalse);
      expect(_actionEnabled(tester, _continueKey), isFalse);
      expect(_actionEnabled(tester, _discardKey), isTrue);

      await _tapAction(tester, _discardKey);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      final clearedPromptly = !c.hasPendingWifiExport;
      final bannerGonePromptly = !_actionPresent(tester, _bannerKey);
      final usableExit =
          clearedPromptly ||
          (_actionPresent(tester, _continueKey) &&
              _actionEnabled(tester, _continueKey)) ||
          (_actionPresent(tester, _discardKey) &&
              _actionEnabled(tester, _discardKey)) ||
          (_actionPresent(tester, _cancelKey) &&
              _actionEnabled(tester, _cancelKey));

      // Let the 12 s encryption handshake timeout settle so no timer is left
      // behind and the stale continue has every chance to proceed.
      await tester.pump(const Duration(seconds: 13));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await _settleReal(tester, rounds: 5);

      expect(
        usableExit,
        isTrue,
        reason: 'discard during preparing must not leave the banner locked '
            'with no usable exit while the handshake is still pending',
      );
      expect(
        clearedPromptly,
        isTrue,
        reason: 'discard during preparing must clear the pending plan promptly, '
            'not stay locked behind the handshake timeout',
      );
      expect(bannerGonePromptly, isTrue);
      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'the pending export plan must remain discarded',
      );
      expect(
        c.errorMessage,
        isNull,
        reason: 'a late handshake timeout must not leave an error message',
      );
      expect(
        c.statusMessage,
        '已取消导出',
        reason: 'a late handshake timeout must not overwrite the cancel '
            'outcome',
      );
      expect(c.phase, isNot(AppPhase.busy));
      expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
      expect(
        find.byKey(const ValueKey(_filesErrorKey)),
        findsNothing,
        reason: 'a late handshake timeout must not show the files error banner',
      );
      expect(
        _wifi.openCalls,
        0,
        reason: 'the stale continue must not open the SoftAP after discard',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'discard during the early pending continue await window is not overwritten '
    'by the later run increment',
    (tester) async {
      const id = 1784924002;
      _wifi.nextPlan = planFor(id);
      _wifi.waitResult = false;
      final c = makeController();
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);
      await _pumpFiles(tester, c);

      final gate = Completer<void>();
      final gatedCall = _wifi.pendingBatchCalls + 1;
      _wifi.pendingBatchGates[gatedCall] = gate;

      await _tapAction(tester, _continueKey);
      await _pumpRealUntil(
        tester,
        () => _wifi.pendingBatchCalls >= gatedCall,
        reason: 'continue parked in the early pendingBatch await',
      );
      await tester.pump();
      expect(c.phase, AppPhase.ready);
      expect(find.text('正在准备继续导出…'), findsOneWidget);
      expect(_actionPresent(tester, _cancelKey), isFalse);
      expect(_actionEnabled(tester, _discardKey), isTrue);

      await _tapAction(tester, _discardKey);
      await _pumpRealUntil(
        tester,
        () => _wifi.cancelCalls >= 1,
        reason: 'discard cancelled before the parked continue resumed',
      );

      gate.complete();
      await _pumpRealUntil(
        tester,
        () => _wifi.openCalls >= 1 || _wifi.discardCalls >= 1,
        reason: 'parked continue either aborts or reaches openSoftAp',
      );
      await _settleReal(tester, rounds: 15);
      expect(
        _wifi.openCalls,
        0,
        reason: 'a discard that raced the early await window must not be '
            'overwritten by the subsequent run increment',
      );
      expect(c.hasPendingWifiExport, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'cancel while the pending resume waits on the handshake restores the '
    'cancel outcome after a late handshake failure',
    () async {
      const id = 1784925101;
      _wifi.nextPlan = planFor(id);
      _ble.writeGate = Completer<void>();
      final c = makeController(encryptReady: false);
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);

      var notifies = 0;
      c.addListener(() => notifies++);

      final pending = c.continuePendingWifiExport();
      await _until(
        () =>
            _ble.writeCalls >= 1 &&
            c.phase == AppPhase.busy &&
            c.statusMessage == '正在准备设备…',
        reason: 'continue parked at the encryption handshake write',
      );
      expect(c.isWifiExportSession, isFalse);
      expect(c.isExporting, isFalse);

      await c.cancelWifiExport();
      await pumpEventQueue(times: 3);
      expect(c.statusMessage, '已取消导出');
      expect(c.errorMessage, isNull);
      expect(_ble.writeCalls, 1);

      final beforeLate = notifies;
      _ble.writeGate!.completeError(StateError('publish key write failed'));
      await _until(
        () => notifies > beforeLate,
        reason: 'late handshake failure published',
      );
      await pumpEventQueue(times: 5);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await pending;

      expect(
        c.errorMessage,
        isNull,
        reason: 'the late shared-handshake failure must be compensated back to '
            'the cancel outcome error',
      );
      expect(
        c.statusMessage,
        '已取消导出',
        reason: 'the cancel outcome status must survive the late handshake '
            'failure',
      );
      expect(c.phase, isNot(AppPhase.busy));
      expect(_wifi.cancelCalls, 1);
      expect(_wifi.openCalls, 0);
      expect(_wifi.waitCalls, 0);
      expect(
        _wifi.nextPlan,
        isNotNull,
        reason: 'cancel keeps the persisted resume plan',
      );
    },
  );

  test(
    'direct discard while the pending resume waits on the handshake clears '
    'promptly and leaves no error after the late failure',
    () async {
      const id = 1784925201;
      _wifi.nextPlan = planFor(id);
      _ble.writeGate = Completer<void>();
      final c = makeController(encryptReady: false);
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);

      final pending = c.continuePendingWifiExport();
      await _until(
        () =>
            _ble.writeCalls >= 1 &&
            c.phase == AppPhase.busy &&
            c.statusMessage == '正在准备设备…',
        reason: 'continue parked at the encryption handshake write',
      );

      await c.discardPendingWifiExport().timeout(const Duration(seconds: 1));
      expect(_wifi.discardCalls, 1);
      expect(c.hasPendingWifiExport, isFalse);
      expect(_wifi.nextPlan, isNull);
      expect(c.phase, isNot(AppPhase.busy));
      expect(c.statusMessage, isNull);
      expect(c.errorMessage, isNull);

      _ble.writeGate!.completeError(StateError('publish key write failed'));
      await pending;
      await pumpEventQueue(times: 5);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(
        c.errorMessage,
        isNull,
        reason: 'the late shared-handshake failure must not surface after a '
            'direct discard',
      );
      expect(c.statusMessage, isNull);
      expect(c.phase, isNot(AppPhase.busy));
      expect(c.hasPendingWifiExport, isFalse);
      expect(_wifi.openCalls, 0);
      expect(_wifi.waitCalls, 0);
    },
  );

  test(
    'a failed direct discard still releases the preparing busy state and a '
    'retry clears the plan',
    () async {
      const id = 1784925202;
      _wifi.nextPlan = planFor(id);
      _ble.writeGate = Completer<void>();
      final c = makeController(encryptReady: false);
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);

      final pending = c.continuePendingWifiExport();
      await _until(
        () =>
            _ble.writeCalls >= 1 &&
            c.phase == AppPhase.busy &&
            c.statusMessage == '正在准备设备…',
        reason: 'continue parked at the encryption handshake write',
      );

      _wifi.discardFailuresRemaining = 1;
      await expectLater(c.discardPendingWifiExport(), throwsStateError);
      expect(_wifi.discardCalls, 1);
      expect(
        c.phase,
        isNot(AppPhase.busy),
        reason: 'invalidating the preparing resume releases its busy state even '
            'when the first journal delete fails',
      );
      expect(c.hasPendingWifiExport, isTrue);
      expect(c.statusMessage, isNull);

      await c.discardPendingWifiExport();
      expect(_wifi.discardCalls, 2);
      expect(c.hasPendingWifiExport, isFalse);
      expect(_wifi.nextPlan, isNull);
      expect(c.phase, isNot(AppPhase.busy));

      _ble.writeGate!.completeError(StateError('publish key write failed'));
      await pending;
      await pumpEventQueue(times: 5);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(c.errorMessage, isNull);
      expect(c.statusMessage, isNull);
      expect(c.phase, isNot(AppPhase.busy));
      expect(_wifi.openCalls, 0);
      expect(_wifi.waitCalls, 0);
    },
  );

  test(
    'cancel during the journal read invalidates the stale resume and leaves '
    'the newer resume lock intact',
    () async {
      final c = makeController();
      const id = 1784925301;
      final path = await writeTarget(id);
      _wifi.nextPlan = planFor(id);
      _wifi.rawPaths = [path];
      _wifi.waitResult = true;
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);

      final gateA = Completer<void>();
      final firstCall = _wifi.pendingBatchCalls + 1;
      _wifi.pendingBatchGates[firstCall] = gateA;
      final first = c.continuePendingWifiExport();
      await _until(
        () => _wifi.pendingBatchCalls >= firstCall,
        reason: 'first continue parked in pendingBatch',
      );

      await c.cancelWifiExport();
      expect(c.statusMessage, '已取消导出');

      final gateB = Completer<void>();
      final secondCall = _wifi.pendingBatchCalls + 1;
      _wifi.pendingBatchGates[secondCall] = gateB;
      final second = c.continuePendingWifiExport();
      expect(
        _wifi.pendingBatchCalls,
        secondCall,
        reason: 'after a cancel a new resume must be able to start while the '
            'stale one is still parked',
      );

      gateA.complete();
      await first;
      await Future<void>.delayed(Duration.zero);
      expect(
        _wifi.openCalls,
        0,
        reason: 'the cancelled stale continue must not open the SoftAP',
      );

      final callsBeforeThird = _wifi.pendingBatchCalls;
      await c.continuePendingWifiExport();
      expect(
        _wifi.pendingBatchCalls,
        callsBeforeThird,
        reason: 'the stale continue cleanup must not clear the newer continue '
            'lock; a third overlapping entry must be refused',
      );
      expect(_wifi.openCalls, 0);

      gateB.complete();
      await second;
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(_wifi.openCalls, 1);
      expect(_wifi.waitCalls, 1);
      expect(_wifi.continuePendingBatchCalls, 1);
      expect(_wifi.nextPlan, isNull);
      expect(c.errorMessage, isNull);
      expect(c.exportProgress.phase, ExportPhase.done);
      expect(c.wifiExportSavedPaths, [path]);
    },
  );

  test(
    'a refresh started before discard cannot restore pending after the '
    'discard clears the journal',
    () async {
      final c = makeController();
      const id = 1784925401;
      _wifi.nextPlan = planFor(id);
      final gate = Completer<void>();
      final gatedCall = _wifi.pendingBatchCalls + 1;
      _wifi.pendingBatchGates[gatedCall] = gate;

      final earlyRefresh = c.refreshPendingWifiExportForTesting();
      await _until(
        () => _wifi.pendingBatchCalls >= gatedCall,
        reason: 'early refresh parked on the journal read',
      );

      await c.discardPendingWifiExport();
      expect(_wifi.discardCalls, 1);
      expect(c.hasPendingWifiExport, isFalse);

      gate.complete();
      await earlyRefresh;

      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'an earlier journal read that completes after discard must '
            'not restore the discarded pending state',
      );
    },
  );

  test(
    'an older refresh completing after a newer refresh cannot override it',
    () async {
      final c = makeController();
      const id = 1784925402;
      _wifi.nextPlan = planFor(id);
      final gate = Completer<void>();
      final gatedCall = _wifi.pendingBatchCalls + 1;
      _wifi.pendingBatchGates[gatedCall] = gate;

      final firstRefresh = c.refreshPendingWifiExportForTesting();
      await _until(
        () => _wifi.pendingBatchCalls >= gatedCall,
        reason: 'first refresh parked on the journal read',
      );

      _wifi.nextPlan = null;
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isFalse);

      gate.complete();
      await firstRefresh;

      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'the later-started refresh must win when refreshes overlap',
      );
    },
  );

  test(
    'the stale continue finally does not release busy owned by a newer fresh '
    'export',
    () async {
      final c = makeController();
      const id = 1784925501;
      c.files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
      _wifi
        ..emitProgress = false
        ..callOnConfigured = false
        ..nextPlan = planFor(id)
        ..waitResult = true
        ..continuePendingBatchError = StateError('transfer failed');

      final gatedCall = _wifi.pendingBatchCalls + 2;
      final gate = Completer<void>();
      _wifi.pendingBatchGates[gatedCall] = gate;

      final old = c.continuePendingWifiExport();
      await _until(
        () => _wifi.pendingBatchCalls >= gatedCall,
        reason: 'old continue parked in its finally refresh',
      );
      expect(c.exportProgress.phase, ExportPhase.error);
      _ble.connectedFlag = true;
      c
        ..connected = true
        ..phase = AppPhase.ready;

      final begin = c.beginWifiExport();
      await begin;
      expect(c.phase, AppPhase.busy);
      final beginStatus = c.statusMessage;

      gate.complete();
      await old;
      await pumpEventQueue(times: 3);

      expect(
        c.phase,
        AppPhase.busy,
        reason: 'the stale continue must not release the newer export busy '
            'state after its refresh completes',
      );
      expect(
        c.statusMessage,
        beginStatus,
        reason: 'the stale continue must not overwrite the newer export status',
      );
      expect(_wifi.openCalls, 2);
    },
  );

  test(
    'discard during the fresh export preparation preserves its transfer '
    'targets',
    () async {
      const id = 1784925601;
      final path = await writeTarget(id);
      final c = makeController();
      c.files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
      _wifi.rawPaths = [path];

      final begin = c.beginWifiExport();
      await c.discardPendingWifiExport();
      expect(c.hasPendingWifiExport, isFalse);
      final ep = await begin;
      expect(ep, isNotNull);
      expect(c.phase, AppPhase.busy);

      final paths = await c.continueWifiExport();
      expect(paths, [path]);
      expect(_wifi.transferFilesCalls, 1);
      expect(_wifi.openCalls, 1);
    },
  );
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _pumpFiles(
  WidgetTester tester,
  RecorderController controller,
) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: const MaterialApp(home: Scaffold(body: FilesBody())),
    ),
  );
  await tester.pump();
}

bool _actionPresent(WidgetTester tester, String key) =>
    find.byKey(ValueKey(key)).evaluate().isNotEmpty;

bool _actionEnabled(WidgetTester tester, String key) {
  final finder = find.byKey(ValueKey(key));
  expect(finder, findsOneWidget, reason: 'missing action $key');
  final widget = tester.widget(finder);
  if (widget is AccentButton) return widget.onPressed != null;
  if (widget is ButtonStyleButton) return widget.onPressed != null;
  if (widget is IconButton) return widget.onPressed != null;
  if (widget is InkWell) return widget.onTap != null;
  final inner = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (candidate) =>
          candidate is AccentButton ||
          candidate is ButtonStyleButton ||
          candidate is IconButton,
    ),
  );
  if (inner.evaluate().isNotEmpty) {
    final child = tester.widget(inner.first);
    if (child is AccentButton) return child.onPressed != null;
    if (child is ButtonStyleButton) return child.onPressed != null;
    if (child is IconButton) return child.onPressed != null;
  }
  fail('unsupported action widget ${widget.runtimeType} for $key');
}

Future<void> _tapAction(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  expect(finder, findsOneWidget, reason: 'missing action $key');
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _pumpRealUntil(
  WidgetTester tester,
  bool Function() predicate, {
  int maxRounds = 400,
  String? reason,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 1));
    if (predicate()) {
      await tester.pump();
      return;
    }
  }
  fail('timed out waiting for ${reason ?? 'condition'}');
}

Future<void> _settleReal(WidgetTester tester, {int rounds = 12}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 1));
  }
  await tester.pump();
}

class _PendingController extends RecorderController {
  _PendingController({
    required BleService ble,
    required WifiExportService wifi,
  }) : super(
         loadPersistedState: false,
         ble: ble,
         wifi: wifi,
         audioProfileSink: (_) async {},
         persistedDeviceLoader: () async =>
             (bound: false, device: null, info: null),
         fileListQuietWindow: const Duration(milliseconds: 10),
         fileListPageTimeout: const Duration(milliseconds: 100),
         fileListRunTimeout: const Duration(milliseconds: 200),
       );

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> stopScan() async {}
}

class _BusyPendingController extends RecorderController {
  _BusyPendingController() : super(loadPersistedState: false) {
    connected = true;
  }

  @override
  bool get hasPendingWifiExport => true;
}

class _PendingBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  int writeCalls = 0;
  Completer<void>? writeGate;
  Object? encryptNotifyError;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writeCalls++;
    if (frame.length > 6 && frame[5] == 0x2E && frame[6] == 0x01) {
      final failure = encryptNotifyError;
      if (failure != null) throw failure;
      final gate = writeGate;
      if (gate != null) await gate.future;
    }
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!_connection.isClosed) _connection.add(false);
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}

class _PendingWifi extends WifiExportService {
  _PendingWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final _progress = StreamController<ExportProgress>.broadcast();

  WifiExportPlan? nextPlan;
  List<String> rawPaths = const [];
  bool waitResult = true;
  bool emitProgress = true;
  bool callOnConfigured = true;
  Object? continuePendingBatchError;
  int discardFailuresRemaining = 0;
  int? pendingBatchGateOn;
  Completer<void>? pendingBatchGate;
  final Map<int, Completer<void>> pendingBatchGates = {};
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int transferFilesCalls = 0;
  int continuePendingBatchCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    final snapshot = nextPlan;
    var gate = pendingBatchGates.remove(pendingBatchCalls);
    if (gate == null && pendingBatchGateOn == pendingBatchCalls) {
      gate = pendingBatchGate;
    }
    if (gate != null) await gate.future;
    return snapshot;
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    openCalls++;
    if (emitProgress) {
      _progress.add(
        ExportProgress(
          phase: ExportPhase.openingSoftAp,
          message: '正在开启设备 SoftAP…',
          ssid: ssid ?? endpoint.ssid,
          password: password ?? endpoint.password,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      _progress.add(
        ExportProgress(
          phase: ExportPhase.awaitJoin,
          message: '设备热点启动中…',
          ssid: ssid ?? endpoint.ssid,
          password: password ?? endpoint.password,
          endpoint: endpoint,
          autoJoinStage: WifiAutoJoinStage.starting,
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }
    if (callOnConfigured && onConfigured != null) await onConfigured();
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    transferFilesCalls++;
    return rawPaths;
  }

  @override
  Future<List<String>> continuePendingBatch() async {
    continuePendingBatchCalls++;
    final failure = continuePendingBatchError;
    if (failure != null) throw failure;
    if (nextPlan == null) return const <String>[];
    final paths = rawPaths;
    nextPlan = null;
    return paths;
  }

  @override
  Future<void> discardPendingBatch() async {
    discardCalls++;
    if (discardFailuresRemaining > 0) {
      discardFailuresRemaining--;
      throw StateError('discard failed');
    }
    nextPlan = null;
  }

  @override
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = WifiExportService.softApProbeInterval,
    Duration timeout = WifiExportService.softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async {
    waitCalls++;
    return waitResult;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _progress.add(
      ExportProgress(phase: ExportPhase.idle, message: '已取消导出'),
    );
  }
}
