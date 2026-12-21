// Localized copy for the Device tab.
//
// Chinese stays byte-identical to the existing UI; English assertions read the
// generated localization catalog instead of hard-coding translated copy.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  _DeviceLocaleController online() {
    final c = _DeviceLocaleController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        productCode: 'D3200',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      );
    addTearDown(c.dispose);
    return c;
  }

  Future<void> pumpDevice(
    WidgetTester tester,
    _DeviceLocaleController controller, {
    required AppLocale locale,
  }) {
    return pumpLocalized(
      tester,
      const DeviceScreen(),
      locale: locale,
      size: const Size(390, 1600),
      theme: AppTheme.light,
      controller: controller,
    );
  }

  testWidgets('connected page keeps the Chinese copy', (tester) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 40,
        charging: true,
        boxBattery: 0,
        serialNumber: 'SN-A-001',
        firmwareVersion: '04.92',
      );
    await pumpDevice(tester, c, locale: AppLocale.zh);

    expect(find.text('设备'), findsOneWidget);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.widgetWithText(SectionLabel, '电量'), findsOneWidget);
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('充电盒'), findsOneWidget);
    expect(find.text('录音'), findsOneWidget);
    expect(find.text('开始录音'), findsOneWidget);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('结束录音'), findsOneWidget);
    expect(find.text('同步设备时钟'), findsOneWidget);
    expect(find.text('配对绑定'), findsOneWidget);
    expect(find.text('绑定'), findsOneWidget);
    expect(find.text('解绑'), findsOneWidget);
    expect(find.text('设备信息'), findsOneWidget);
    expect(find.text('产品'), findsOneWidget);
    expect(find.text('序列号'), findsOneWidget);
    expect(find.text('固件版本'), findsOneWidget);
    expect(find.text('存储'), findsOneWidget);
    expect(find.text('危险操作'), findsOneWidget);
    expect(find.text('恢复出厂设置'), findsOneWidget);
    expect(
      find.text('恢复出厂会清除设备设置；设备端录音不会自动备份，请先在「录音库」的设备端下载需要保留的录音。'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('connected page renders the generated English copy', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 40,
        charging: true,
        boxBattery: 0,
        serialNumber: 'SN-A-001',
        firmwareVersion: '04.92',
      );
    await pumpDevice(tester, c, locale: AppLocale.en);

    expect(find.text(en.navDevice), findsOneWidget);
    expect(find.text(en.menuStateConnected), findsOneWidget);
    expect(find.widgetWithText(SectionLabel, en.commonBattery), findsOneWidget);
    expect(find.text(en.deviceMicLabel), findsOneWidget);
    expect(find.text(en.deviceBoxLabel), findsOneWidget);
    expect(find.text(en.commonRecordingTitle), findsOneWidget);
    expect(find.text(en.menuStartRecording), findsOneWidget);
    expect(find.text(en.detailPause), findsOneWidget);
    expect(find.text(en.menuStopRecording), findsOneWidget);
    expect(find.text(en.deviceSyncClock), findsOneWidget);
    expect(find.text(en.deviceSectionPairing), findsOneWidget);
    expect(find.text(en.deviceBind), findsOneWidget);
    expect(find.text(en.menuUnbind), findsOneWidget);
    expect(find.text(en.deviceSectionInfo), findsOneWidget);
    expect(find.text(en.deviceInfoProduct), findsOneWidget);
    expect(find.text(en.deviceInfoSerial), findsOneWidget);
    expect(find.text(en.deviceInfoFirmware), findsOneWidget);
    expect(find.text(en.deviceInfoStorage), findsOneWidget);
    expect(find.text(en.deviceSectionDanger), findsOneWidget);
    expect(find.text(en.deviceFactoryReset), findsOneWidget);
    expect(find.text(en.deviceFactoryResetWarning), findsOneWidget);
    // Device data stays verbatim, never translated.
    expect(find.text('soundcore Work'), findsOneWidget);
    expect(find.text('D3200'), findsOneWidget);
    expect(find.text('SN-A-001'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('battery placeholder localizes when no snapshot arrived', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c, locale: AppLocale.en);
    expect(find.text(en.deviceBatteryReading), findsOneWidget);
    expect(find.text('—'), findsWidgets);
    await pumpDevice(tester, c, locale: AppLocale.zh);
    expect(find.text(zh.deviceBatteryReading), findsOneWidget);
    expect(find.text('电量读取中…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('recording controls localize active, paused and queued labels', (
    tester,
  ) async {
    final c = online()
      ..startEnabled = true
      ..stopEnabled = true
      ..resumeEnabled = true;
    await pumpDevice(tester, c, locale: AppLocale.en);

    expect(find.text(en.menuStartRecording), findsOneWidget);
    expect(find.text(en.detailPause), findsOneWidget);
    expect(find.text(en.menuStopRecording), findsOneWidget);

    c
      ..queued = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.menuCancelQueuedStart), findsOneWidget);
    expect(find.text(en.menuStopRecording), findsNothing);

    c
      ..queued = false
      ..paused = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.commonPaused), findsOneWidget);
    expect(find.text(en.commonResume), findsOneWidget);

    c
      ..paused = false
      ..recording = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.deviceRecordingActive), findsOneWidget);
    expect(find.text(en.detailPause), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unbind dialog keeps the Chinese copy', (tester) async {
    final c = online()..bound = true;
    await pumpDevice(tester, c, locale: AppLocale.zh);

    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();
    expect(find.text('确认解绑？'), findsOneWidget);
    expect(
      find.text(
        '解绑命令与飞书相同，payload 00。\n'
        '解绑不会清空录音或恢复出厂。\n'
        '成功后会断开连接。\n'
        '解绑只移除本机的绑定记录，设备上的录音仍会保留。',
      ),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.unbindCalls, 0);

    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '解绑'));
    await tester.pumpAndSettle();
    expect(c.unbindCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unbind dialog renders the generated English copy', (
    tester,
  ) async {
    final c = online()..bound = true;
    await pumpDevice(tester, c, locale: AppLocale.en);

    await tester.tap(find.text(en.menuUnbind));
    await tester.pumpAndSettle();
    expect(find.text(en.menuUnbindTitle), findsOneWidget);
    expect(
      find.text(
        '${en.menuUnbindBody1}\n${en.menuUnbindBody2}\n'
        '${en.menuUnbindBody3}\n${en.menuUnbindBody4}',
      ),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, en.commonCancel));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.unbindCalls, 0);

    await tester.tap(find.text(en.menuUnbind));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, en.menuUnbind));
    await tester.pumpAndSettle();
    expect(c.unbindCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('factory reset dialog keeps the Chinese copy', (tester) async {
    final c = online();
    await pumpDevice(tester, c, locale: AppLocale.zh);

    await tester.tap(find.text('恢复出厂设置'));
    await tester.pumpAndSettle();
    expect(find.text('确定恢复出厂设置？'), findsOneWidget);
    expect(find.text('将发送重置指令，设备将恢复默认设置。'), findsOneWidget);
    expect(
      find.text('本操作不会自动备份设备端录音，请先在「录音库」的设备端下载需要保留的录音。'),
      findsOneWidget,
    );
    expect(find.widgetWithText(TextButton, '取消'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '确认恢复出厂设置'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '确认恢复出厂设置'));
    await tester.pumpAndSettle();
    expect(c.resetCalls, 1);
  });

  testWidgets('factory reset dialog renders the generated English copy', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c, locale: AppLocale.en);

    await tester.tap(find.text(en.deviceFactoryReset));
    await tester.pumpAndSettle();
    expect(find.text(en.deviceFactoryResetConfirmTitle), findsOneWidget);
    expect(find.text(en.deviceFactoryResetConfirmBody1), findsOneWidget);
    expect(find.text(en.deviceFactoryResetConfirmBody2), findsOneWidget);
    expect(
      find.widgetWithText(TextButton, en.commonCancel),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(TextButton, en.deviceFactoryResetConfirmAction),
      findsOneWidget,
    );
    await tester.tap(
      find.widgetWithText(TextButton, en.deviceFactoryResetConfirmAction),
    );
    await tester.pumpAndSettle();
    expect(c.resetCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unknown-take banner and busy tooltips render in English', (
    tester,
  ) async {
    final c = online()
      ..unknownTake = true
      ..cancelNotice = true;
    await pumpDevice(tester, c, locale: AppLocale.en);

    expect(find.text(en.deviceTakeUnknownHint), findsOneWidget);
    expect(find.text(en.homeAutoStartCancelled), findsOneWidget);
    expect(find.byTooltip(en.deviceTakeOpenHint), findsOneWidget);
    expect(find.byTooltip(en.devicePairBlockedTakeUnknown), findsOneWidget);

    c
      ..unknownTake = false
      ..cancelNotice = false
      ..bound = true
      ..phase = AppPhase.busy
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.deviceTakeUnknownHint), findsNothing);
    expect(find.text(en.homeAutoStartCancelled), findsNothing);
    expect(find.byTooltip(en.deviceCommandBusy), findsNWidgets(2));
    expect(find.byTooltip(en.deviceBoundTooltip), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline no-device page keeps the Chinese copy', (tester) async {
    final c = _DeviceLocaleController();
    addTearDown(c.dispose);
    await pumpDevice(tester, c, locale: AppLocale.zh);

    expect(find.text('设备'), findsOneWidget);
    expect(find.text('尚未连接设备'), findsOneWidget);
    expect(find.text('扫描附近的 soundcore Work（D3200）并连接。'), findsOneWidget);
    expect(find.text('扫描设备'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline bound device renders the generated English copy', (
    tester,
  ) async {
    final c = _DeviceLocaleController()
      ..bound = true
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        productCode: 'D3200',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      );
    addTearDown(c.dispose);
    await pumpDevice(tester, c, locale: AppLocale.en);

    expect(find.text(en.navDevice), findsOneWidget);
    expect(find.text('soundcore Work'), findsOneWidget);
    expect(find.text(en.deviceBound), findsOneWidget);
    expect(find.text(en.deviceOfflineHint), findsOneWidget);
    expect(find.text(en.deviceReconnectBound), findsOneWidget);
    expect(find.byTooltip(en.deviceReconnectBound), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == en.deviceOfflineSemantics,
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline connecting and scanning states localize in English', (
    tester,
  ) async {
    final c = _DeviceLocaleController()
      ..phase = AppPhase.connecting
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        productCode: 'D3200',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      );
    addTearDown(c.dispose);
    await pumpDevice(tester, c, locale: AppLocale.en);
    expect(find.text(en.deviceConnectingDevice), findsOneWidget);
    expect(find.text(en.menuStateConnecting), findsOneWidget);

    c
      ..phase = AppPhase.scanning
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.homeScanningNearby), findsOneWidget);
    expect(find.text(en.deviceScanning), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _DeviceLocaleController extends RecorderController {
  _DeviceLocaleController() : super(loadPersistedState: false);

  DeviceInfoModel? deviceInfo;
  bool paused = false;
  bool startEnabled = false;
  bool pauseEnabled = false;
  bool stopEnabled = false;
  bool resetEnabled = true;
  bool resumeEnabled = false;
  bool unknownTake = false;
  bool queued = false;
  bool cancelNotice = false;
  int unbindCalls = 0;
  int resetCalls = 0;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) => deviceInfo;

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  bool get startQueued => queued;

  @override
  bool get startCancelNotice => cancelNotice;

  @override
  bool get canStartRecording => connected && startEnabled;

  @override
  bool get canPauseRecording => connected && pauseEnabled;

  @override
  bool get canStopRecording => connected && stopEnabled;

  @override
  bool get canResetDevice => connected && resetEnabled;

  @override
  bool get recordingPaused => paused;

  @override
  bool get canResumeRecording => connected && paused && resumeEnabled;

  @override
  void clearStartCancelNotice() {
    cancelNotice = false;
    notifyListeners();
  }

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }

  @override
  Future<bool> startRecord() async => true;

  @override
  Future<void> pauseRecord() async {}

  @override
  Future<void> resumeRecord() async {}

  @override
  Future<void> stopRecord() async {}

  @override
  Future<void> bindDevice() async {}

  @override
  Future<void> unbindDevice() async {
    unbindCalls++;
  }

  @override
  Future<void> resetDevice() async {
    resetCalls++;
  }

  @override
  Future<void> syncTime({bool showFeedback = true}) async {}

  @override
  Future<void> refreshInfo({bool silent = false}) async {}

  @override
  Future<void> disconnectDevice() async {}
}
