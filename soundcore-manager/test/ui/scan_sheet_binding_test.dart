// Scan sheet binding safety: only this Mac's saved unit is treated as bound;
// a stranger's bound advertisement needs explicit confirmation, and rows are
// ordered saved-first then by signal strength with clear identity labels.

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpSheet(
    WidgetTester tester,
    _ScanBindingController controller, {
    Size size = const Size(390, 844),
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
          home: const Scaffold(body: ScanDevicesSheet()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('a stranger bound advertisement is never auto-claimed and '
      'connecting requires confirmation', (tester) async {
    final stranger = ScannedDevice(
      id: 'stranger-1',
      name: 'soundcore Work 2',
      rssi: -42,
      macAddress: 'AA:BB:CC:DD:EE:FF',
      isBoundAdvertised: true,
      isD3200: true,
    );
    final c = _ScanBindingController()..devices = [stranger];
    addTearDown(c.dispose);

    await pumpSheet(tester, c);

    expect(c.connectCalls, 0, reason: 'never auto-connect an unsaved device');
    expect(find.text('已被其他设备绑定'), findsOneWidget);
    expect(find.text('MAC 尾号 EEFF'), findsOneWidget);
    expect(find.text('本机已绑定'), findsNothing);
    expect(find.text('-42 dBm'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // First tap opens the warning; cancelling never connects.
    await tester.tap(find.text(stranger.displayName));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('scan-bound-elsewhere-dialog')),
      findsOneWidget,
    );
    expect(find.text('该设备已被其他设备绑定'), findsOneWidget);
    final bodyText = find.textContaining('soundcore Work 2');
    expect(bodyText, findsWidgets);
    expect(find.textContaining('EEFF'), findsWidgets);
    expect(c.connectCalls, 0);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.connectCalls, 0);

    // Confirming performs the connect exactly once.
    await tester.tap(find.text(stranger.displayName));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('scan-bound-elsewhere-confirm')),
    );
    await tester.pumpAndSettle();
    expect(c.connectCalls, 1);
    expect(c.lastConnected?.id, stranger.id);
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'saved device sorts first and rows label bound/unpaired/elsewhere '
    'with tail ids',
    (tester) async {
      final saved = ScannedDevice(
        id: 'own-device',
        name: 'soundcore Work Own',
        rssi: -85,
        macAddress: '11:22:33:44:55:66',
        isBoundAdvertised: true,
        isD3200: true,
      );
      final stranger = ScannedDevice(
        id: 'stranger-device',
        name: 'soundcore Work Stranger',
        rssi: -30,
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isBoundAdvertised: true,
        isD3200: true,
      );
      final unpaired = ScannedDevice(
        id: 'device-ab12',
        name: 'soundcore Work Free',
        rssi: -50,
        isD3200: true,
      );
      final c = _ScanBindingController()
        ..bound = true
        ..connected = true
        ..lastKnownDevice = saved
        ..devices = [unpaired, stranger, saved];
      addTearDown(c.dispose);

      await pumpSheet(tester, c);

      expect(c.connectCalls, 0);
      expect(find.text('本机已绑定'), findsOneWidget);
      expect(find.text('已被其他设备绑定'), findsOneWidget);
      expect(find.text('未配对'), findsOneWidget);
      expect(find.text('MAC 尾号 5566'), findsOneWidget);
      expect(find.text('MAC 尾号 EEFF'), findsOneWidget);
      expect(find.text('ID 尾号 ab12'), findsOneWidget);
      expect(find.text('-85 dBm'), findsOneWidget);
      expect(find.text('-30 dBm'), findsOneWidget);
      expect(find.text('-50 dBm'), findsOneWidget);

      final savedY = tester.getTopLeft(find.text(saved.displayName)).dy;
      final strangerY = tester.getTopLeft(find.text(stranger.displayName)).dy;
      final unpairedY = tester.getTopLeft(find.text(unpaired.displayName)).dy;
      expect(savedY, lessThan(strangerY), reason: 'saved device sorts first');
      expect(
        strangerY,
        lessThan(unpairedY),
        reason: 'remaining devices sort by RSSI descending',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an unpaired device connects directly without a warning dialog', (
    tester,
  ) async {
    final unpaired = ScannedDevice(
      id: 'device-zz99',
      name: 'soundcore Work Free',
      rssi: -60,
      isD3200: true,
    );
    final c = _ScanBindingController()..devices = [unpaired];
    addTearDown(c.dispose);

    await pumpSheet(tester, c);
    expect(find.text('未配对'), findsOneWidget);
    expect(find.text('ID 尾号 zz99'), findsOneWidget);

    await tester.tap(find.text(unpaired.displayName));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.connectCalls, 1);
    expect(c.lastConnected?.id, unpaired.id);
    expect(tester.takeException(), isNull);
  });
}

class _ScanBindingController extends RecorderController {
  _ScanBindingController() : super(loadPersistedState: false);

  int connectCalls = 0;
  ScannedDevice? lastConnected;

  @override
  Future<void> startScan() async {}

  @override
  void resetScanBackoff() {}

  @override
  Future<void> connect(ScannedDevice d) async {
    connectCalls++;
    lastConnected = d;
  }
}
