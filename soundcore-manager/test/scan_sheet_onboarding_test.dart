// B5: a previously bound device reconnects silently. The bind onboarding
// belongs to the first pairing / a manually selected new device only.

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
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
  }) async {
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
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
}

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
