// Regression coverage for the scan sheet in the smallest supported window
// (720x560) at 2x text with a long BLE error and a discovered device: the
// device row must remain reachable and tappable, and the sheet must not
// overflow its 82% height bound while a scan is still running.

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ScannedDevice d3200() => ScannedDevice(
    id: 'd3200-1',
    name: 'soundcore Work',
    rssi: -72,
    productCode: 'D3200',
    isD3200: true,
  );

  String longError() =>
      List.filled(12, '蓝牙连接失败：设备未响应，请靠近后重试。').join();

  Future<void> pumpSheetViaModal(
    WidgetTester tester,
    _ScanController controller, {
    Size size = const Size(720, 560),
    double scale = 2,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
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
                  backgroundColor: AppColors.bgElevated,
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
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> expectDeviceSelectable(
    WidgetTester tester,
    _ScanController controller,
    ScannedDevice target,
  ) async {
    final name = find.text(target.displayName);
    expect(
      name,
      findsOneWidget,
      reason: 'the discovered device must stay in the sheet content',
    );
    // A scrollable layout may place the row below the fold; scroll it in.
    await tester.ensureVisible(name);
    await tester.pump();

    final card = find.ancestor(of: name, matching: find.byType(SurfaceCard));
    expect(card, findsOneWidget);
    final sheetRect = tester.getRect(find.byType(ScanDevicesSheet));
    expect(
      tester.getRect(card).intersect(sheetRect).height,
      greaterThanOrEqualTo(44),
      reason: 'the device row must occupy a usable visible area in the sheet',
    );
    final tappable = name.hitTestable();
    expect(
      tappable,
      findsOneWidget,
      reason:
          'the device row must be hittable, not clipped inside a collapsed '
          'list viewport',
    );
    await tester.tap(tappable);
    await tester.pump();
    expect(controller.connectCalls, 1);
    expect(controller.lastConnected?.id, target.id);
  }

  testWidgets('a found device stays selectable at 720x560 / 2x with a long '
      'error', (tester) async {
    final target = d3200();
    final c = _ScanController()
      ..devices = [target]
      ..phase = AppPhase.idle
      ..errorMessage = longError();
    addTearDown(c.dispose);

    await pumpSheetViaModal(tester, c);

    expect(tester.takeException(), isNull);
    await expectDeviceSelectable(tester, c, target);
    expect(tester.takeException(), isNull);
  });

  testWidgets('scanning with a long error at 720x560 / 2x does not overflow '
      'and keeps the device selectable', (tester) async {
    final target = d3200();
    final c = _ScanController()
      ..devices = [target]
      ..phase = AppPhase.scanning
      ..errorMessage = longError();
    addTearDown(c.dispose);

    await pumpSheetViaModal(tester, c);

    expect(
      tester.takeException(),
      isNull,
      reason:
          'the fixed header, error banner and rescan row must fit within the '
          '82% sheet height bound while a scan is running',
    );
    await expectDeviceSelectable(tester, c, target);
    expect(tester.takeException(), isNull);
  });
}

class _ScanController extends RecorderController {
  _ScanController() : super(loadPersistedState: false);

  int connectCalls = 0;
  ScannedDevice? lastConnected;

  @override
  void resetScanBackoff() {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> connect(ScannedDevice d) async {
    connectCalls++;
    lastConnected = d;
  }

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }
}
