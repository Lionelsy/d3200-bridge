// Pending-export banner cancellation and discard windows.
//
// These cases cover the in-flight action locks, exact failure copy, retry
// behavior, the transferring error row, synchronously throwing controller
// methods and the 320x560@2x layout with all three actions visible.

import 'dart:async';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_surface_isolation.dart';

const _bannerKey = 'files-pending-export-banner';
const _continueKey = 'files-pending-export-continue';
const _discardKey = 'files-pending-export-discard';
const _cancelKey = 'files-pending-export-cancel';
const _blockedKey = 'files-pending-export-blocked';
const _errorKey = 'files-pending-export-error';
const _statusKey = 'files-pending-export-status';

final _fakeEndpoint = WifiEndpoint(
  ssid: 'WiFi-test',
  password: '12345678',
  ip: '192.168.4.1',
  port: 4433,
);

ExportProgress _transferProgress({String? error}) => ExportProgress(
  phase: ExportPhase.transferring,
  message: '正在传输 会议…',
  endpoint: _fakeEndpoint,
  currentFileIndex: 1,
  totalFiles: 4,
  bytesReceived: 512,
  bytesExpected: 1024,
  error: error,
);

late AppTestRoot _root;

class _WindowFakeController extends RecorderController {
  _WindowFakeController() : super(loadPersistedState: false) {
    connected = true;
  }

  bool pendingFlag = true;
  Completer<void>? cancelGate;
  Completer<void>? discardGate;
  bool cancelThrows = false;
  bool discardAlwaysThrows = false;
  bool discardLeavesPending = false;
  bool continuePendingSyncThrows = false;
  bool continueWifiSyncThrows = false;

  int cancelCalls = 0;
  int discardCalls = 0;
  int continuePendingCalls = 0;
  int continueWifiCalls = 0;

  @override
  bool get hasPendingWifiExport => pendingFlag;

  @override
  Future<void> continuePendingWifiExport() {
    continuePendingCalls++;
    if (continuePendingSyncThrows) {
      throw StateError('continue exploded');
    }
    phase = AppPhase.busy;
    notifyListeners();
    return Future<void>.value();
  }

  @override
  Future<List<String>> continueWifiExport() {
    continueWifiCalls++;
    if (continueWifiSyncThrows) {
      throw StateError('manual exploded');
    }
    return Future<List<String>>.value(const []);
  }

  @override
  Future<void> cancelWifiExport() async {
    cancelCalls++;
    if (cancelThrows) throw StateError('cancel failed');
    final gate = cancelGate;
    if (gate != null) await gate.future;
    exportProgress = ExportProgress(
      phase: ExportPhase.idle,
      message: '已取消导出',
    );
    notifyListeners();
  }

  @override
  Future<void> discardPendingWifiExport() async {
    discardCalls++;
    if (discardAlwaysThrows) throw StateError('discard failed');
    if (discardLeavesPending) return;
    final gate = discardGate;
    if (gate != null) await gate.future;
    pendingFlag = false;
    notifyListeners();
  }
}

Future<void> _pumpFiles(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(390, 844),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        key: UniqueKey(),
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const Scaffold(body: FilesBody()),
      ),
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
  expect(widget, isA<AccentButton>(), reason: 'unexpected action $key');
  return (widget as AccentButton).onPressed != null;
}

Future<void> _tapAction(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  expect(finder, findsOneWidget, reason: 'missing action $key');
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  int maxPumps = 60,
  required String reason,
}) async {
  for (var i = 0; i < maxPumps; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    if (predicate()) return;
  }
  fail('timed out waiting for $reason');
}

Finder _errorBox() => find.byKey(const ValueKey(_errorKey));

void _expectErrorText(WidgetTester tester, String expected) {
  final error = _errorBox();
  expect(error, findsOneWidget);
  expect(
    find.descendant(of: error, matching: find.text(expected)),
    findsOneWidget,
  );
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('files_pending_cancel_window_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(installSettingsSurfaceIsolation);

  tearDown(clearSettingsSurfaceIsolation);

  testWidgets('取消在途锁定与失败重试', (tester) async {
    final gate = Completer<void>();
    final c = _WindowFakeController()
      ..exportProgress = _transferProgress()
      ..cancelGate = gate;
    addTearDown(c.dispose);
    await _pumpFiles(tester, c);

    expect(_actionEnabled(tester, _cancelKey), isTrue);
    await _tapAction(tester, _cancelKey);
    await _pumpUntil(
      tester,
      () => c.cancelCalls == 1,
      reason: 'cancel action parked on its gate',
    );

    final status = find.byKey(const ValueKey(_statusKey));
    expect(status, findsOneWidget);
    expect(tester.widget<Text>(status).data, '正在取消导出…');
    for (final key in const [_continueKey, _discardKey, _cancelKey]) {
      expect(_actionEnabled(tester, key), isFalse, reason: key);
    }
    await tester.tap(find.byKey(const ValueKey(_cancelKey)), warnIfMissed: false);
    await tester.pump();
    expect(c.cancelCalls, 1, reason: 'a locked cancel button cannot re-enter');

    gate.complete();
    await _pumpUntil(
      tester,
      () => _actionPresent(tester, _cancelKey) == false,
      reason: 'cancel completes and drops its cancel action',
    );
    await tester.pump();
    expect(find.byKey(const ValueKey(_statusKey)), findsNothing);
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    expect(c.pendingFlag, isTrue);
    expect(_actionEnabled(tester, _continueKey), isTrue);
    expect(_actionEnabled(tester, _discardKey), isTrue);
    expect(tester.takeException(), isNull);

    // A throwing cancel surfaces its exact copy and restores the actions so
    // the user can retry.
    final failing = _WindowFakeController()
      ..exportProgress = _transferProgress()
      ..cancelThrows = true;
    addTearDown(failing.dispose);
    await _pumpFiles(tester, failing);
    expect(_actionEnabled(tester, _cancelKey), isTrue);
    await _tapAction(tester, _cancelKey);
    await _pumpUntil(
      tester,
      () =>
          failing.cancelCalls == 1 &&
          _actionPresent(tester, _errorKey) &&
          _actionEnabled(tester, _cancelKey),
      reason: 'cancel failure restores the actions',
    );
    _expectErrorText(tester, '取消导出失败：Bad state: cancel failed');
    expect(failing.pendingFlag, isTrue);
    expect(_actionEnabled(tester, _discardKey), isTrue);
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);

    failing.cancelThrows = false;
    await _tapAction(tester, _cancelKey);
    await _pumpUntil(
      tester,
      () => failing.cancelCalls == 2 && !_actionPresent(tester, _cancelKey),
      reason: 'cancel retry succeeds',
    );
    await tester.pump();
    expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    expect(_actionEnabled(tester, _continueKey), isTrue);
    expect(_actionEnabled(tester, _discardKey), isTrue);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('丢弃在途顺序、两种失败文案与取消抛错吞掉', (tester) async {
    // In-flight discard: cancel the live session first, then discard; all
    // actions stay locked until the plan is gone.
    final cancelGate = Completer<void>();
    final discardGate = Completer<void>();
    final c = _WindowFakeController()
      ..exportProgress = _transferProgress()
      ..cancelGate = cancelGate
      ..discardGate = discardGate;
    addTearDown(c.dispose);
    await _pumpFiles(tester, c);
    await _tapAction(tester, _discardKey);
    await _pumpUntil(
      tester,
      () => c.cancelCalls == 1,
      reason: 'discard cancels the live session first',
    );
    final status = find.byKey(const ValueKey(_statusKey));
    expect(status, findsOneWidget);
    expect(tester.widget<Text>(status).data, '正在丢弃续传计划…');
    for (final key in const [_continueKey, _discardKey, _cancelKey]) {
      expect(_actionEnabled(tester, key), isFalse, reason: key);
    }
    expect(c.discardCalls, 0);

    cancelGate.complete();
    await _pumpUntil(
      tester,
      () => c.discardCalls == 1,
      reason: 'discard runs after the cancellation drains',
    );
    expect(tester.widget<Text>(status).data, '正在丢弃续传计划…');
    expect(
      _actionPresent(tester, _cancelKey),
      isFalse,
      reason: 'idle progress removes the cancel action',
    );
    expect(_actionEnabled(tester, _continueKey), isFalse);
    expect(_actionEnabled(tester, _discardKey), isFalse);

    discardGate.complete();
    await _pumpUntil(
      tester,
      () => !c.pendingFlag,
      reason: 'discard clears the pending plan',
    );
    await _pumpUntil(
      tester,
      () => !_actionPresent(tester, _bannerKey),
      reason: 'banner hides after discard',
    );
    expect(c.cancelCalls, 1);
    expect(c.discardCalls, 1);
    expect(tester.takeException(), isNull);

    // Always-throwing discard retries once after 500 ms and reports the
    // precise error while keeping the banner usable.
    final always = _WindowFakeController()
      ..exportProgress = _transferProgress()
      ..discardAlwaysThrows = true;
    addTearDown(always.dispose);
    await _pumpFiles(tester, always);
    await _tapAction(tester, _discardKey);
    await tester.pump(const Duration(milliseconds: 190));
    expect(always.cancelCalls, 1);
    expect(always.discardCalls, 1);
    expect(always.pendingFlag, isTrue);
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.pump();
    expect(always.discardCalls, 2);
    _expectErrorText(tester, '未能丢弃续传计划：Bad state: discard failed');
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    expect(_actionEnabled(tester, _continueKey), isTrue);
    expect(_actionEnabled(tester, _discardKey), isTrue);
    expect(always.cancelCalls, 1);
    expect(tester.takeException(), isNull);

    always.discardAlwaysThrows = false;
    await _tapAction(tester, _discardKey);
    await _pumpUntil(
      tester,
      () => always.discardCalls == 3 && !always.pendingFlag,
      reason: 'manual discard retry succeeds',
    );
    await _pumpUntil(
      tester,
      () => !_actionPresent(tester, _bannerKey),
      reason: 'banner hides after manual retry',
    );
    expect(always.cancelCalls, 1, reason: 'idle retry must not cancel again');
    expect(tester.takeException(), isNull);

    // A no-throw discard that leaves the plan pending falls back to the
    // generic retry copy.
    final leaves = _WindowFakeController()
      ..exportProgress = _transferProgress()
      ..discardLeavesPending = true;
    addTearDown(leaves.dispose);
    await _pumpFiles(tester, leaves);
    await _tapAction(tester, _discardKey);
    await tester.pump(const Duration(milliseconds: 190));
    expect(leaves.discardCalls, 1);
    expect(leaves.pendingFlag, isTrue);
    expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.pump();
    expect(leaves.discardCalls, 2);
    _expectErrorText(tester, '未能丢弃续传计划，请稍后重试。');
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    expect(_actionEnabled(tester, _discardKey), isTrue);
    expect(tester.takeException(), isNull);

    // A throwing cancel is swallowed while discarding; the plan still clears.
    final cancelThrows = _WindowFakeController()
      ..exportProgress = _transferProgress()
      ..cancelThrows = true;
    addTearDown(cancelThrows.dispose);
    await _pumpFiles(tester, cancelThrows);
    await _tapAction(tester, _discardKey);
    await _pumpUntil(
      tester,
      () =>
          cancelThrows.cancelCalls == 1 &&
          cancelThrows.discardCalls == 1 &&
          !cancelThrows.pendingFlag,
      reason: 'discard proceeds after cancel throws',
    );
    await _pumpUntil(
      tester,
      () => !_actionPresent(tester, _bannerKey),
      reason: 'banner hides after swallowed cancel failure',
    );
    expect(cancelThrows.cancelCalls, 1);
    expect(cancelThrows.discardCalls, 1);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('传输中错误行、同步抛错文案与 2x 无溢出', (tester) async {
    // The active transfer error renders under the progress bar, not in the
    // idle blocked-reason slot.
    final c = _WindowFakeController()
      ..exportProgress = _transferProgress(error: '传输中断，请重试');
    addTearDown(c.dispose);
    await _pumpFiles(tester, c);
    final bars = tester
        .widgetList<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator),
        )
        .where((bar) => bar.value != null)
        .toList();
    expect(bars, isNotEmpty);
    _expectErrorText(tester, '传输中断，请重试');
    expect(find.byKey(const ValueKey(_blockedKey)), findsNothing);
    expect(_actionEnabled(tester, _cancelKey), isTrue);
    expect(tester.takeException(), isNull);

    // Synchronous throw from continuePendingWifiExport is caught and shows
    // the standard continue failure copy.
    final syncPending = _WindowFakeController()
      ..continuePendingSyncThrows = true;
    addTearDown(syncPending.dispose);
    await _pumpFiles(tester, syncPending);
    expect(_actionEnabled(tester, _continueKey), isTrue);
    await _tapAction(tester, _continueKey);
    await _pumpUntil(
      tester,
      () =>
          syncPending.continuePendingCalls == 1 &&
          _actionPresent(tester, _errorKey),
      reason: 'sync-throwing pending continue surfaces its error',
    );
    _expectErrorText(tester, '未能开始继续导出：请确认设备已连接，且当前没有录音或传输。');
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    expect(_actionEnabled(tester, _continueKey), isTrue);
    expect(tester.takeException(), isNull);

    // The same for a synchronously throwing manual continue during awaitJoin.
    final manualWait = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: '未能自动连接设备热点，请手动加入「WiFi-test」',
      ssid: 'WiFi-test',
      password: '12345678',
      endpoint: _fakeEndpoint,
    );
    final syncManual = _WindowFakeController()
      ..exportProgress = manualWait
      ..continueWifiSyncThrows = true;
    addTearDown(syncManual.dispose);
    await _pumpFiles(tester, syncManual);
    expect(_actionEnabled(tester, _continueKey), isTrue);
    expect(_actionPresent(tester, _cancelKey), isFalse);
    await _tapAction(tester, _continueKey);
    await _pumpUntil(
      tester,
      () =>
          syncManual.continueWifiCalls == 1 && _actionPresent(tester, _errorKey),
      reason: 'sync-throwing manual continue surfaces its error',
    );
    _expectErrorText(tester, '未能开始继续导出：请确认已加入设备热点后重试。');
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    expect(_actionEnabled(tester, _continueKey), isTrue);
    expect(tester.takeException(), isNull);

    // 320x560 at 2x keeps the transferring banner error and all three actions
    // reachable without overflow.
    final narrow = _WindowFakeController()
      ..exportProgress = _transferProgress(error: '传输中断，请重试');
    addTearDown(narrow.dispose);
    await _pumpFiles(tester, narrow, size: const Size(320, 560), scale: 2);
    expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
    _expectErrorText(tester, '传输中断，请重试');
    expect(tester.takeException(), isNull);
    for (final key in const [_continueKey, _discardKey, _cancelKey]) {
      final action = find.byKey(ValueKey(key));
      expect(action, findsOneWidget, reason: key);
      await tester.ensureVisible(action);
      await tester.pump();
      expect(action.hitTestable(), findsOneWidget, reason: key);
      expect(
        tester.getSize(action).height,
        greaterThanOrEqualTo(AppLayout.controlMd),
        reason: key,
      );
    }
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });
}
