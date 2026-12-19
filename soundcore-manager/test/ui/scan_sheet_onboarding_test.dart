// A previously bound device reconnects silently. The bind onboarding
// belongs to the first pairing / a manually selected new device only.

import 'dart:async';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ScannedDevice device({String id = 'device-1', bool bound = false}) =>
      ScannedDevice(
        id: id,
        name: 'soundcore Work',
        rssi: -40,
        isBoundAdvertised: bound,
        isD3200: true,
      );

  Future<void> openSheet(
    WidgetTester tester,
    _SheetController controller, {
    bool settle = true,
    bool disableAnimations = false,
  }) async {
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: disableAnimations,
            ),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                key: const ValueKey('open-scan-sheet'),
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  useSafeArea: true,
                  builder: (_) =>
                      ChangeNotifierProvider<RecorderController>.value(
                        value: controller,
                        child: const ScanDevicesSheet(),
                      ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-scan-sheet')));
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      // The empty-list guide panel pulses forever, so `pumpAndSettle` would
      // time out; fixed pumps complete the modal transition instead.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  /// Opens the sheet through the production entry point
  /// ([showScanDevicesSheet]) instead of mounting [ScanDevicesSheet] directly.
  Future<void> openSheetFromEntryPoint(
    WidgetTester tester,
    _SheetController controller,
  ) async {
    await tester.pumpWidget(
      // Explicit type argument: `showScanDevicesSheet` reads
      // `RecorderController`, so the provider must be keyed on the base type.
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                key: const ValueKey('open-scan-entry'),
                onPressed: () => showScanDevicesSheet(context),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-scan-entry')));
    // Empty list / scanning panels animate forever, so fixed pumps replace
    // `pumpAndSettle`: one builds the route and runs the post-frame reset, the
    // second completes the modal transition.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('auto-connecting a bound device skips the onboarding', (
    tester,
  ) async {
    final d = device();
    final c = _SheetController()
      ..bound = true
      ..lastKnownDevice = d
      ..devices = [d];
    addTearDown(c.dispose);

    await openSheet(tester, c);
    // The post-frame auto-connect runs, succeeds, and closes the sheet.
    await tester.pumpAndSettle();

    expect(c.connectCalls, 1);
    // Only the sheet mount reset the ladder; the sheet's own auto-reconnect
    // is not a user attempt, so it keeps the current backoff step.
    expect(c.resetCalls, 1);
    expect(c.events, ['reset', 'scan', 'connect']);
    expect(find.byType(ScanDevicesSheet), findsNothing);
    expect(find.byType(ConnectOnboarding), findsNothing);
  });

  testWidgets('manually selecting a new device still shows the onboarding', (
    tester,
  ) async {
    final d = device();
    final c = _SheetController()..devices = [d];
    addTearDown(c.dispose);

    await openSheet(tester, c);
    expect(c.resetCalls, 1);
    await tester.tap(find.text(d.displayName));
    await tester.pumpAndSettle();

    expect(c.connectCalls, 1);
    // A manual pick is an explicit attempt: it resets before connecting.
    expect(c.resetCalls, 2);
    expect(c.events, ['reset', 'scan', 'reset', 'connect']);
    expect(find.byType(ConnectOnboarding), findsOneWidget);
  });

  testWidgets('opening the scan sheet resets the ladder before scanning', (
    tester,
  ) async {
    final c = _SheetController();
    addTearDown(c.dispose);

    await openSheetFromEntryPoint(tester, c);

    // The entry point resets, then the mounted sheet resets again in its
    // post-frame callback; every scan it starts is preceded by a reset.
    expect(c.resetCalls, greaterThanOrEqualTo(2));
    expect(c.scanCalls, greaterThanOrEqualTo(1));
    expect(c.events.take(2).toList(), ['reset', 'scan']);
    expect(find.byType(ScanDevicesSheet), findsOneWidget);
  });

  testWidgets('opening the sheet while scanning resets but never rescans', (
    tester,
  ) async {
    final c = _SheetController()..phase = AppPhase.scanning;
    addTearDown(c.dispose);

    await openSheetFromEntryPoint(tester, c);

    expect(c.resetCalls, greaterThanOrEqualTo(2));
    expect(c.scanCalls, 0, reason: 'a running scan is not restarted');
    expect(find.byType(ScanDevicesSheet), findsOneWidget);
  });

  testWidgets('the rescan button resets before starting another scan', (
    tester,
  ) async {
    final c = _SheetController();
    addTearDown(c.dispose);

    await openSheet(tester, c, settle: false);
    expect(c.resetCalls, 1);
    expect(c.scanCalls, 1);

    await tester.tap(find.text('重新扫描'));
    await tester.pump();

    expect(c.resetCalls, 2);
    expect(c.scanCalls, 2);
    expect(c.events.sublist(c.events.length - 2), ['reset', 'scan']);
  });

  testWidgets('closing the sheet while a manual connect is pending is safe', (
    tester,
  ) async {
    final d = device();
    final c = _PendingConnectController()..devices = [d];
    addTearDown(c.dispose);
    await openSheet(tester, c);

    await tester.tap(find.text(d.displayName));
    await tester.pump();
    expect(c.connectCalls, 1);
    expect(c.pendingDevice?.id, d.id);

    // Close the sheet while link negotiation is still in flight.
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(ScanDevicesSheet), findsNothing);

    c.completeConnect();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(ConnectOnboarding), findsNothing);
    expect(find.byType(ScanDevicesSheet), findsNothing);
  });

  testWidgets('closing the sheet while auto-reconnect is pending is safe', (
    tester,
  ) async {
    final d = device(bound: true);
    final c = _PendingConnectController()
      ..bound = true
      ..lastKnownDevice = d
      ..devices = [d];
    addTearDown(c.dispose);
    await openSheet(tester, c);

    expect(c.connectCalls, 1);
    expect(c.pendingDevice?.id, d.id);
    expect(c.events, ['reset', 'scan', 'connect']);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(ScanDevicesSheet), findsNothing);

    c.completeConnect();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(ConnectOnboarding), findsNothing);
    expect(find.byType(ScanDevicesSheet), findsNothing);
  });

  testWidgets('减弱动态效果时扫描引导脉冲保持静态', (tester) async {
    final c = _SheetController();
    addTearDown(c.dispose);
    await openSheet(tester, c, settle: false, disableAnimations: true);
    expect(find.text('将麦克风放入充电盒'), findsOneWidget);

    final glow = _guideGlow();
    final ring = _guideRing();
    expect(glow, findsOneWidget);
    expect(ring, findsOneWidget);
    final glowBefore = tester.getSize(glow);
    final ringBefore = tester.getSize(ring);
    expect(glowBefore.width, inInclusiveRange(120, 160));
    expect(ringBefore.width, inInclusiveRange(18, 24));

    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.getSize(glow), glowBefore, reason: '减弱动态效果时光晕不得继续缩放');
    expect(tester.getSize(ring), ringBefore, reason: '减弱动态效果时提示环不得继续缩放');
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '减弱动态效果时循环动画必须停止排帧',
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('允许动态效果时扫描引导脉冲继续呼吸', (tester) async {
    final c = _SheetController();
    addTearDown(c.dispose);
    await openSheet(tester, c, settle: false);

    final glow = _guideGlow();
    final ring = _guideRing();
    expect(glow, findsOneWidget);
    expect(ring, findsOneWidget);
    final glowBefore = tester.getSize(glow);
    final ringBefore = tester.getSize(ring);

    await tester.pump(const Duration(milliseconds: 800));
    expect(
      tester.getSize(glow),
      isNot(glowBefore),
      reason: '未减弱动态效果时光晕应保持原有呼吸动画',
    );
    expect(tester.getSize(ring), isNot(ringBefore));
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('manual onboarding is keyboard operable through every step', (
    tester,
  ) async {
    final d = device();
    final c = _SheetController()..devices = [d];
    addTearDown(c.dispose);
    await openSheet(tester, c, disableAnimations: true);
    await tester.tap(find.text(d.displayName));
    await tester.pumpAndSettle();

    expect(find.byType(ConnectOnboarding), findsOneWidget);
    expect(
      find.text('扫描设备'),
      findsNothing,
      reason: 'the onboarding sheet owns the header and close action',
    );

    final close = find.byTooltip('关闭引导');
    final primary = find.widgetWithText(TextButton, '继续');
    expect(close, findsOneWidget);
    expect(primary, findsOneWidget);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final order = await _collectFocusOrder(tester, {
      'close': close,
      'primary': primary,
    });
    expect(order, ['close', 'primary']);

    Future<void> activate(Finder target) async {
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await _tabTo(tester, target);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
    }

    await activate(primary);
    expect(find.text('开始录音'), findsOneWidget);

    await activate(find.widgetWithText(TextButton, '下一步'));
    expect(find.text('佩戴麦克风'), findsOneWidget);

    await activate(find.widgetWithText(TextButton, '下一步'));
    expect(find.text('下载录音'), findsOneWidget);

    await activate(find.widgetWithText(FilledButton, '我知道了'));
    expect(find.byType(ScanDevicesSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('onboarding close button exposes its tooltip and closes from '
      'the keyboard', (tester) async {
    final handle = tester.ensureSemantics();
    final d = device();
    final c = _SheetController()..devices = [d];
    addTearDown(c.dispose);
    await openSheet(tester, c, disableAnimations: true);
    await tester.tap(find.text(d.displayName));
    await tester.pumpAndSettle();

    final close = find.byTooltip('关闭引导');
    expect(close, findsOneWidget);
    final data = tester.getSemantics(close).getSemanticsData();
    expect(data.tooltip, '关闭引导');
    expect(data.flagsCollection.isButton, isTrue);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tabTo(tester, close);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byType(ScanDevicesSheet), findsNothing);
    expect(tester.takeException(), isNull);
    handle.dispose();
  });
}

bool _focusWithin(Finder finder) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  if (finder.evaluate().contains(context)) return true;
  var found = false;
  context.visitAncestorElements((element) {
    if (finder.evaluate().contains(element)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

Future<void> _tabTo(WidgetTester tester, Finder target, {int max = 40}) async {
  for (var i = 0; i < max; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus never reached $target within $max Tab presses');
}

Future<List<String>> _collectFocusOrder(
  WidgetTester tester,
  Map<String, Finder> targets, {
  int max = 40,
}) async {
  final seen = <String>[];
  for (var i = 0; i < max && seen.length < targets.length; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    for (final entry in targets.entries) {
      if (!seen.contains(entry.key) && _focusWithin(entry.value)) {
        seen.add(entry.key);
      }
    }
  }
  return seen;
}

/// The 120–160 pt soft accent glow behind the case illustration.
Finder _guideGlow() => find.byWidgetPredicate((widget) {
  if (widget is! Container) return false;
  final decoration = widget.decoration;
  final constraints = widget.constraints;
  return decoration is BoxDecoration &&
      decoration.shape == BoxShape.circle &&
      decoration.border == null &&
      constraints != null &&
      constraints.isTight &&
      constraints.minWidth >= 120 &&
      constraints.minWidth == constraints.minHeight;
});

/// The 18–24 pt hinted press ring on the case button.
Finder _guideRing() => find.byWidgetPredicate((widget) {
  if (widget is! Container) return false;
  final decoration = widget.decoration;
  final constraints = widget.constraints;
  return decoration is BoxDecoration &&
      decoration.shape == BoxShape.circle &&
      decoration.border != null &&
      constraints != null &&
      constraints.isTight &&
      constraints.minWidth >= 18 &&
      constraints.minWidth <= 24;
});

class _SheetController extends RecorderController {
  _SheetController() : super(loadPersistedState: false);

  int connectCalls = 0;
  int scanCalls = 0;
  int resetCalls = 0;

  /// Ordered record of the user-path calls the sheet makes.
  final List<String> events = <String>[];

  @override
  void resetScanBackoff() {
    resetCalls++;
    events.add('reset');
  }

  @override
  Future<void> startScan() async {
    scanCalls++;
    events.add('scan');
  }

  @override
  Future<void> connect(ScannedDevice d) async {
    connectCalls++;
    events.add('connect');
    connected = true;
    notifyListeners();
  }

  @override
  Future<void> refreshInfo({bool silent = false}) async {}
}

/// Holds [connect] open until the test completes it, so the sheet can be
/// dismissed while a link attempt is still in flight.
class _PendingConnectController extends _SheetController {
  final Completer<void> _connectCompleter = Completer<void>();
  ScannedDevice? pendingDevice;

  @override
  Future<void> connect(ScannedDevice d) {
    connectCalls++;
    pendingDevice = d;
    events.add('connect');
    return _connectCompleter.future.then((_) {
      connected = true;
      notifyListeners();
    });
  }

  void completeConnect() {
    if (!_connectCompleter.isCompleted) _connectCompleter.complete();
  }
}
