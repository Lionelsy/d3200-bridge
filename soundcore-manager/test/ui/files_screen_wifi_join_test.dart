import 'dart:async';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> pumpFiles(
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
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> openSheet(
    WidgetTester tester,
    _JoinController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    await pumpFiles(tester, controller, size: size, scale: scale);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('通过 Wi-Fi 下载全部'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  bool isAccentEnabled(WidgetTester tester, Finder finder) {
    final widget = tester.widget(finder);
    if (widget is AccentButton) return widget.onPressed != null;
    if (widget is ButtonStyleButton) return widget.onPressed != null;
    fail('unsupported button widget ${widget.runtimeType}');
  }

  testWidgets(
    'hotspot wait shows a single probe state, never polls every 2 s and '
    'auto-starts once',
    (tester) async {
      late _JoinController c;
      final gate = Completer<bool>();
      c = _JoinController()..awaitGate = gate;
      addTearDown(c.dispose);

      await openSheet(tester, c);
      expect(find.text('正在检测热点…'), findsOneWidget);
      expect(c.awaitCalls, 1);
      expect(c.isOnSoftApCalls, 0);
      expect(c.continueCalls, 0);

      await tester.pump(const Duration(milliseconds: 2100));
      expect(c.awaitCalls, 1);
      expect(c.isOnSoftApCalls, 0);
      expect(c.continueCalls, 0);

      gate.complete(true);
      await tester.pumpAndSettle();
      expect(c.awaitCalls, 1);
      expect(c.continueCalls, 1);
      expect(find.text('已保存 1 个文件'), findsOneWidget);
      expect(find.text('Wi‑Fi 导出'), findsNothing);

      await tester.pump(const Duration(milliseconds: 2100));
      expect(c.awaitCalls, 1);
      expect(c.continueCalls, 1);
      expect(c.isOnSoftApCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed hotspot wait falls back to manual credentials, copy feedback, '
    'settings guidance and manual continue',
    (tester) async {
      late _JoinController c;
      final gate = Completer<void>();
      c = _JoinController()
        ..onAwait = () async {
          c.setProgressMessage('正在自动连接设备热点「Wi-Fi-test」…');
          await gate.future;
          c.setProgressMessage('未能自动连接设备热点，请手动加入「Wi-Fi-test」');
          return false;
        };
      addTearDown(c.dispose);

      await openSheet(tester, c);
      final status = find.byKey(const ValueKey('wifi-join-status'));
      expect(status, findsOneWidget);
      expect(
        find.descendant(
          of: status,
          matching: find.textContaining('正在自动连接设备热点'),
        ),
        findsOneWidget,
      );
      expect(find.text('正在检测热点…'), findsOneWidget);

      gate.complete();
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: status,
          matching: find.textContaining('未能自动连接设备热点'),
        ),
        findsOneWidget,
      );
      expect(find.text('手动加入热点（可能隐藏）'), findsOneWidget);
      expect(find.text('WiFi-test'), findsWidgets);
      expect(find.text('12345678'), findsWidgets);

      final settingsButton = find.widgetWithText(AccentButton, '打开 Wi‑Fi 设置');
      expect(settingsButton, findsOneWidget);
      expect(isAccentEnabled(tester, settingsButton), isTrue);
      expect(c.continueCalls, 0);
      expect(c.awaitCalls, 1);

      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.tap(find.byTooltip('复制 SSID'));
      await tester.pump();
      expect(copied, ['WiFi-test']);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('已复制 SSID'), findsOneWidget);

      final primary = find.byKey(const ValueKey('wifi-export-primary'));
      expect(primary, findsOneWidget);
      expect(isAccentEnabled(tester, primary), isTrue);
      await tester.tap(primary);
      await tester.pumpAndSettle();
      expect(c.continueCalls, 1);
      expect(find.text('已保存 1 个文件'), findsOneWidget);
      expect(find.text('Wi‑Fi 导出'), findsNothing);

      await tester.pump(const Duration(milliseconds: 2100));
      expect(c.continueCalls, 1);
      expect(c.awaitCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a throwing hotspot wait falls back without crashing', (
    tester,
  ) async {
    final c = _JoinController()..awaitError = StateError('network probe failed');
    addTearDown(c.dispose);
    await openSheet(tester, c);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(c.awaitCalls, 1);
    expect(c.continueCalls, 0);
    expect(find.text('正在检测热点…'), findsNothing);
    expect(find.text('手动加入热点（可能隐藏）'), findsOneWidget);
    expect(find.widgetWithText(AccentButton, '打开 Wi‑Fi 设置'), findsOneWidget);
    final primary = find.byKey(const ValueKey('wifi-export-primary'));
    expect(primary, findsOneWidget);
    expect(isAccentEnabled(tester, primary), isTrue);

    await tester.tap(primary);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.continueCalls, 1);
    expect(find.text('已保存 1 个文件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an all-rejected auto attempt stays open and never auto-retries', (
    tester,
  ) async {
    final c = _JoinController()
      ..awaitResult = true
      ..rejectAll = true;
    addTearDown(c.dispose);
    await openSheet(tester, c);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(c.awaitCalls, 1);
    expect(c.continueCalls, 1);
    expect(find.text('Wi‑Fi 导出'), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-export-error')), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 2100));
    expect(c.continueCalls, 1);
    await tester.tap(find.byKey(const ValueKey('wifi-export-close')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Wi‑Fi 导出'), findsNothing);
    await tester.pump(const Duration(milliseconds: 2100));
    expect(c.continueCalls, 1);
    expect(c.awaitCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disposing while the hotspot wait is pending is safe', (
    tester,
  ) async {
    final gate = Completer<bool>();
    final c = _JoinController()..awaitGate = gate;
    addTearDown(c.dispose);
    await openSheet(tester, c);
    expect(c.awaitCalls, 1);
    expect(find.text('正在检测热点…'), findsOneWidget);

    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SizedBox.shrink())),
    );
    await tester.pump();
    gate.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(c.continueCalls, 0);
    expect(tester.takeException(), isNull);
  });
}

class _JoinController extends RecorderController {
  _JoinController() : super(loadPersistedState: false) {
    connected = true;
    files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
  }

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  bool awaitResult = false;
  Object? awaitError;
  Future<bool> Function()? onAwait;
  Completer<bool>? awaitGate;
  Future<void> Function()? onContinue;
  bool rejectAll = false;
  int awaitCalls = 0;
  int isOnSoftApCalls = 0;
  int continueCalls = 0;

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: '请连接 Wi-Fi「${endpoint.ssid}」，然后点「继续导出」',
      ssid: endpoint.ssid,
      password: endpoint.password,
      endpoint: endpoint,
    );
    notifyListeners();
    return endpoint;
  }

  @override
  Future<bool> isOnSoftApNetwork() async {
    isOnSoftApCalls++;
    return false;
  }

  @override
  Future<bool> awaitSoftApNetwork() async {
    awaitCalls++;
    final handler = onAwait;
    if (handler != null) return handler();
    final gate = awaitGate;
    if (gate != null) return gate.future;
    final error = awaitError;
    if (error != null) throw error;
    return awaitResult;
  }

  void setProgressMessage(String message) {
    exportProgress = exportProgress.copyWith(message: message);
    notifyListeners();
  }

  @override
  Future<List<String>> continueWifiExport() async {
    continueCalls++;
    final handler = onContinue;
    if (handler != null) {
      await handler();
      return const [];
    }
    if (rejectAll) {
      wifiExportVerified = true;
      wifiExportSavedPaths = const [];
      wifiExportRejectedPaths = const ['1700000000.opus.bin'];
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出完成但没有完整文件',
        savedPaths: const [],
        error: '没有可用的导出文件，请重试',
      );
      notifyListeners();
      return const [];
    }
    wifiExportVerified = true;
    wifiExportSavedPaths = const ['/tmp/1700000000.wav'];
    wifiExportRejectedPaths = const [];
    exportProgress = exportProgress.copyWith(
      phase: ExportPhase.done,
      message: '已导出 1 个完整文件',
      savedPaths: wifiExportSavedPaths,
      clearError: true,
    );
    notifyListeners();
    return wifiExportSavedPaths;
  }
}
