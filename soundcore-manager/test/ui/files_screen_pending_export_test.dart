import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/device_take_authority.dart';
import '../support/notification_isolation.dart';

final _fakeEndpoint = WifiEndpoint(
  ssid: 'WiFi-test',
  password: '12345678',
  ip: '192.168.4.1',
  port: 4433,
);

const _bannerKey = 'files-pending-export-banner';
const _continueKey = 'files-pending-export-continue';
const _discardKey = 'files-pending-export-discard';
const _cancelKey = 'files-pending-export-cancel';
const _blockedKey = 'files-pending-export-blocked';
const _errorKey = 'files-pending-export-error';
const _verifyingKey = 'files-pending-export-verifying';

late AppTestRoot _root;
late _TestWifi _wifi;
late _ResumeBle _ble;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  setUpAll(() async {
    _root = await installAppTestRoot('files_pending_export_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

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

  bool actionPresent(WidgetTester tester, String key) =>
      find.byKey(ValueKey(key)).evaluate().isNotEmpty;

  bool actionEnabled(WidgetTester tester, String key) {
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

  Future<void> tapAction(WidgetTester tester, String key) async {
    final finder = find.byKey(ValueKey(key));
    expect(finder, findsOneWidget, reason: 'missing action $key');
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> pumpFakeUntil(
    WidgetTester tester,
    bool Function() predicate, {
    int maxPumps = 40,
    String? reason,
  }) async {
    for (var i = 0; i < maxPumps; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      if (predicate()) return;
    }
    fail('timed out waiting for ${reason ?? 'condition'}');
  }

  Future<void> pumpRealUntil(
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

  Future<void> settleReal(WidgetTester tester, {int rounds = 12}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 1));
    }
    await tester.pump();
  }

  _PendingFakeController fakeController({
    ExportProgress? progress,
    void Function(_PendingFakeController controller)? configure,
  }) {
    final c = _PendingFakeController();
    if (progress != null) c.exportProgress = progress;
    configure?.call(c);
    addTearDown(c.dispose);
    return c;
  }

  group('pending export banner with fake controller', () {
    testWidgets('no pending plan renders no pending banner', (tester) async {
      final c = fakeController(configure: (c) => c.pendingFlag = false);
      await pumpFiles(tester, c);
      expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
      expect(find.text('上次导出未完成'), findsNothing);
      expect(find.byKey(const ValueKey(_continueKey)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('idle pending banner offers continue and discard', (
      tester,
    ) async {
      final c = fakeController();
      await pumpFiles(tester, c);

      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
      expect(find.text('上次导出未完成'), findsOneWidget);
      expect(find.textContaining('还剩'), findsNothing);
      expect(find.byKey(const ValueKey('files-export-banner')), findsNothing);
      expect(
        find.textContaining('丢弃不会删除已导出的文件'),
        findsOneWidget,
      );
      expect(actionEnabled(tester, _continueKey), isTrue);
      expect(actionEnabled(tester, _discardKey), isTrue);
      expect(actionPresent(tester, _cancelKey), isFalse);

      await tapAction(tester, _continueKey);
      await pumpFakeUntil(
        tester,
        () => c.continuePendingCalls == 1,
        reason: 'continue entry invoked once',
      );
      expect(c.continuePendingCalls, 1);
      expect(c.continueWifiCalls, 0);
      expect(find.byKey(const ValueKey(_errorKey)), findsNothing);

      await tapAction(tester, _discardKey);
      await pumpFakeUntil(
        tester,
        () => c.discardCalls == 1 && !c.pendingFlag,
        reason: 'discard clears the pending plan',
      );
      expect(c.discardCalls, 1);
      expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    final visibleStates =
        <
          ({
            String name,
            ExportProgress progress,
            bool verified,
            bool continueEnabled,
            bool cancelExpected,
          })
        >[
          (
            name: 'idle',
            progress: ExportProgress(),
            verified: false,
            continueEnabled: true,
            cancelExpected: false,
          ),
          (
            name: 'openingSoftAp',
            progress: ExportProgress(
              phase: ExportPhase.openingSoftAp,
              message: '正在开启设备 SoftAP…',
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: true,
          ),
          (
            name: 'connectingWs',
            progress: ExportProgress(
              phase: ExportPhase.connectingWs,
              message: '正在连接 WebSocket',
              endpoint: _fakeEndpoint,
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: true,
          ),
          (
            name: 'transferring',
            progress: ExportProgress(
              phase: ExportPhase.transferring,
              message: '正在传输 会议…',
              endpoint: _fakeEndpoint,
              currentFileIndex: 1,
              totalFiles: 4,
              bytesReceived: 512,
              bytesExpected: 1024,
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: true,
          ),
          (
            name: 'closing',
            progress: ExportProgress(
              phase: ExportPhase.closing,
              message: '正在关闭导出…',
              endpoint: _fakeEndpoint,
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: true,
          ),
          (
            name: 'awaitJoin auto starting',
            progress: ExportProgress(
              phase: ExportPhase.awaitJoin,
              message: '设备热点启动中…',
              endpoint: _fakeEndpoint,
              autoJoinStage: WifiAutoJoinStage.starting,
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: true,
          ),
          (
            name: 'awaitJoin auto joining',
            progress: ExportProgress(
              phase: ExportPhase.awaitJoin,
              message: '正在自动连接设备热点「WiFi-test」…',
              endpoint: _fakeEndpoint,
              autoJoinStage: WifiAutoJoinStage.joining,
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: true,
          ),
          (
            name: 'awaitJoin auto connected',
            progress: ExportProgress(
              phase: ExportPhase.awaitJoin,
              message: '已连接设备热点「WiFi-test」',
              endpoint: _fakeEndpoint,
              autoJoinStage: WifiAutoJoinStage.connected,
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: true,
          ),
          (
            name: 'awaitJoin manual',
            progress: ExportProgress(
              phase: ExportPhase.awaitJoin,
              message: '未能自动连接设备热点，请手动加入「WiFi-test」',
              ssid: 'WiFi-test',
              password: '12345678',
              endpoint: _fakeEndpoint,
            ),
            verified: false,
            continueEnabled: true,
            cancelExpected: false,
          ),
          (
            name: 'done unverified',
            progress: ExportProgress(
              phase: ExportPhase.done,
              message: '正在校验文件完整性…',
              verifyingIntegrity: true,
            ),
            verified: false,
            continueEnabled: false,
            cancelExpected: false,
          ),
          (
            name: 'done verified',
            progress: ExportProgress(
              phase: ExportPhase.done,
              message: '已导出 1 个完整文件',
            ),
            verified: true,
            continueEnabled: true,
            cancelExpected: false,
          ),
          (
            name: 'error unverified',
            progress: ExportProgress(
              phase: ExportPhase.error,
              message: '导出完成但没有完整文件',
              error: '没有可用的导出文件，请重试',
            ),
            verified: false,
            continueEnabled: true,
            cancelExpected: false,
          ),
          (
            name: 'error verified',
            progress: ExportProgress(
              phase: ExportPhase.error,
              message: '导出完成但没有完整文件',
              error: '没有可用的导出文件，请重试',
            ),
            verified: true,
            continueEnabled: true,
            cancelExpected: false,
          ),
        ];

    for (final state in visibleStates) {
      testWidgets(
        '${state.name} keeps an operable exit and expected action states',
        (tester) async {
          final c = fakeController(
            progress: state.progress,
            configure: (c) => c.wifiExportVerified = state.verified,
          );
          await pumpFiles(tester, c);

          expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
          expect(find.text('上次导出未完成'), findsOneWidget);
          final continueEnabled = actionEnabled(tester, _continueKey);
          final discardEnabled = actionEnabled(tester, _discardKey);
          final cancelPresent = actionPresent(tester, _cancelKey);
          final cancelEnabled = cancelPresent
              ? actionEnabled(tester, _cancelKey)
              : false;
          expect(continueEnabled, state.continueEnabled);
          expect(discardEnabled, isTrue);
          expect(cancelPresent, state.cancelExpected);
          expect(
            continueEnabled || discardEnabled || cancelEnabled,
            isTrue,
            reason: '${state.name} must not strand the user',
          );
          if (state.name == 'done unverified') {
            expect(
              find.byKey(const ValueKey(_verifyingKey)),
              findsNothing,
            );
            expect(
              find.descendant(
                of: find.byKey(const ValueKey(_blockedKey)),
                matching: find.text('正在校验文件完整性…'),
              ),
              findsOneWidget,
            );
          }
          if (state.name == 'awaitJoin manual') {
            expect(find.textContaining('WiFi-test'), findsWidgets);
            expect(find.textContaining('12345678'), findsWidgets);
          }
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('transferring renders batch progress and cancel keeps the plan', (
      tester,
    ) async {
      final progress = ExportProgress(
        phase: ExportPhase.transferring,
        message: '正在传输 会议…',
        endpoint: _fakeEndpoint,
        currentFileIndex: 1,
        totalFiles: 4,
        bytesReceived: 512,
        bytesExpected: 1024,
      );
      final expectedFraction = progress.batchFraction;
      final c = fakeController(progress: progress);
      await pumpFiles(tester, c);

      final bars = tester
          .widgetList<LinearProgressIndicator>(
            find.byType(LinearProgressIndicator),
          )
          .where((bar) => bar.value != null)
          .toList();
      expect(bars, isNotEmpty);
      expect(
        bars.any((bar) => (bar.value! - expectedFraction).abs() < 0.0001),
        isTrue,
      );
      expect(find.textContaining('文件 2 / 4'), findsOneWidget);
      expect(find.textContaining('KB'), findsWidgets);
      expect(actionEnabled(tester, _continueKey), isFalse);
      expect(actionEnabled(tester, _discardKey), isTrue);
      expect(actionEnabled(tester, _cancelKey), isTrue);

      await tapAction(tester, _cancelKey);
      await pumpFakeUntil(
        tester,
        () => c.cancelCalls == 1,
        reason: 'cancel action calls cancelWifiExport',
      );
      expect(c.cancelCalls, 1);
      expect(c.discardCalls, 0);
      expect(c.pendingFlag, isTrue);
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
      expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    final blockedStates =
        <
          ({
            String name,
            String reason,
            void Function(_PendingFakeController) apply,
          })
        >[
          (
            name: 'disconnected',
            reason: '请先连接设备后再继续导出',
            apply: (c) => c.connected = false,
          ),
          (
            name: 'unknown take',
            reason: '录音状态待确认，请先结束录音',
            apply: (c) => c.fakeTakeMayBeOpen = true,
          ),
          (
            name: 'recording',
            reason: '录音保存完成后再继续导出',
            apply: (c) => c.recording = true,
          ),
          (
            name: 'paused',
            reason: '录音保存完成后再继续导出',
            apply: (c) => c.fakeRecordingPaused = true,
          ),
          (
            name: 'realtime active',
            reason: '录音保存完成后再继续导出',
            apply: (c) =>
                c.realtimeState = const RealtimeStreamState(active: true),
          ),
          (
            name: 'file processing busy',
            reason: '录音保存完成后再继续导出',
            apply: (c) => c.fakeFileProcessingBusy = true,
          ),
          (
            name: 'ble batch active',
            reason: '当前传输结束后再继续导出',
            apply: (c) => c.fakeBleBatch = true,
          ),
          (
            name: 'downloading file',
            reason: '当前传输结束后再继续导出',
            apply: (c) => c.downloadingFileId = 42,
          ),
          (
            name: 'auto transfer active',
            reason: '当前传输结束后再继续导出',
            apply: (c) => c.fakeAutoTransfer = true,
          ),
          (
            name: 'wifi export session',
            reason: '当前导出结束后再继续',
            apply: (c) => c.exportProgress = ExportProgress(
              phase: ExportPhase.awaitJoin,
            ),
          ),
          (
            name: 'controller busy',
            reason: '设备忙碌中，请稍后再继续导出',
            apply: (c) => c.phase = AppPhase.busy,
          ),
        ];

    for (final state in blockedStates) {
      testWidgets('${state.name} blocks continue with an inline reason', (
        tester,
      ) async {
        final c = fakeController(configure: state.apply);
        await pumpFiles(tester, c);

        expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
        expect(actionEnabled(tester, _continueKey), isFalse);
        expect(actionEnabled(tester, _discardKey), isTrue);
        final blocked = find.byKey(const ValueKey(_blockedKey));
        expect(blocked, findsOneWidget);
        expect(
          find.descendant(of: blocked, matching: find.text(state.reason)),
          findsOneWidget,
        );
        expect(find.byTooltip(state.reason), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'a controller that becomes busy blocks continue and keeps discard',
      (tester) async {
        final c = fakeController();
        await pumpFiles(tester, c);
        expect(actionEnabled(tester, _continueKey), isTrue);
        expect(actionEnabled(tester, _discardKey), isTrue);

        c
          ..phase = AppPhase.busy
          ..statusMessage = '正在准备下载…'
          ..notifyListeners();
        await tester.pump();

        expect(actionEnabled(tester, _continueKey), isFalse);
        expect(actionEnabled(tester, _discardKey), isTrue);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey(_blockedKey)),
            matching: find.text('设备忙碌中，请稍后再继续导出'),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'discard during preparing does not wait for the pending continue future',
      (tester) async {
        final gate = Completer<void>();
        final c = fakeController(configure: (c) => c.continueGate = gate);
        await pumpFiles(tester, c);

        await tapAction(tester, _continueKey);
        await pumpFakeUntil(
          tester,
          () => c.continuePendingCalls == 1,
          reason: 'continue parked before publishing an export session',
        );
        expect(actionEnabled(tester, _continueKey), isFalse);
        expect(actionEnabled(tester, _discardKey), isTrue);

        await tapAction(tester, _discardKey);
        await pumpFakeUntil(
          tester,
          () => c.cancelCalls == 1 && c.discardCalls == 1 && !c.pendingFlag,
          reason: 'discard clears promptly without draining the pending future',
        );
        expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
        expect(find.byKey(const ValueKey(_errorKey)), findsNothing);

        gate.complete();
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'rejected or throwing continue shows an error and keeps the banner retryable',
      (tester) async {
        final c = fakeController(configure: (c) => c.continueRejects = true);
        await pumpFiles(tester, c);
        await tapAction(tester, _continueKey);
        await pumpFakeUntil(
          tester,
          () => c.continuePendingCalls == 1,
          reason: 'rejected continue attempted',
        );
        expect(
          find.byKey(const ValueKey(_errorKey)),
          findsOneWidget,
        );
        expect(
          find.text('未能开始继续导出：请确认设备已连接，且当前没有录音或传输。'),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
        expect(actionEnabled(tester, _continueKey), isTrue);
        expect(tester.takeException(), isNull);

        final throwing = fakeController(
          configure: (c) => c.continueThrows = true,
        );
        await pumpFiles(tester, throwing);
        await tapAction(tester, _continueKey);
        await pumpFakeUntil(
          tester,
          () => throwing.continuePendingCalls == 1,
          reason: 'throwing continue attempted',
        );
        expect(find.byKey(const ValueKey(_errorKey)), findsOneWidget);
        expect(
          find.text('未能开始继续导出：请确认设备已连接，且当前没有录音或传输。'),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
        expect(actionEnabled(tester, _continueKey), isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'verifying is bounded to an in-flight future on an unverified done state',
      (tester) async {
        final gate = Completer<void>();
        final c = fakeController(configure: (c) => c.continueGate = gate);
        await pumpFiles(tester, c);
        await tapAction(tester, _continueKey);
        await pumpFakeUntil(
          tester,
          () => c.continuePendingCalls == 1,
          reason: 'continue pending',
        );

        c
          ..exportProgress = ExportProgress(
            phase: ExportPhase.done,
            message: '已导出 1 个完整文件',
            savedPaths: const ['/tmp/1700000000.opus'],
          )
          ..wifiExportVerified = false
          ..notifyListeners();
        await tester.pump();

        expect(find.byKey(const ValueKey(_verifyingKey)), findsOneWidget);
        expect(find.text('正在校验文件完整性…'), findsOneWidget);
        expect(find.byKey(const ValueKey(_blockedKey)), findsNothing);
        expect(actionEnabled(tester, _continueKey), isFalse);
        expect(actionEnabled(tester, _discardKey), isTrue);
        expect(actionEnabled(tester, _cancelKey), isTrue);

        gate.complete();
        await pumpFakeUntil(
          tester,
          () => !actionPresent(tester, _cancelKey),
          reason: 'future completes and leaves the verifying state',
        );
        await tester.pump();
        expect(find.byKey(const ValueKey(_verifyingKey)), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey(_blockedKey)),
            matching: find.text('正在校验文件完整性…'),
          ),
          findsOneWidget,
        );
        expect(actionEnabled(tester, _continueKey), isFalse);
        expect(actionEnabled(tester, _discardKey), isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('manual wait continues through continueWifiExport only', (
      tester,
    ) async {
      final progress = ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '未能自动连接设备热点，请手动加入「WiFi-test」',
        ssid: 'WiFi-test',
        password: '12345678',
        endpoint: _fakeEndpoint,
      );
      final c = fakeController(progress: progress);
      await pumpFiles(tester, c);
      expect(find.textContaining('WiFi-test'), findsWidgets);
      expect(find.textContaining('12345678'), findsWidgets);
      expect(actionEnabled(tester, _continueKey), isTrue);
      expect(actionEnabled(tester, _discardKey), isTrue);
      expect(actionPresent(tester, _cancelKey), isFalse);

      await tapAction(tester, _continueKey);
      await pumpFakeUntil(
        tester,
        () => c.continueWifiCalls == 1,
        reason: 'manual continue invoked',
      );
      expect(c.continueWifiCalls, 1);
      expect(c.continuePendingCalls, 0);
      expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
      expect(
        find.byKey(const ValueKey(_bannerKey)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('manual wait rejection surfaces its own retry error', (
      tester,
    ) async {
      final progress = ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '未能自动连接设备热点，请手动加入「WiFi-test」',
        ssid: 'WiFi-test',
        password: '12345678',
        endpoint: _fakeEndpoint,
      );
      final c = fakeController(
        progress: progress,
        configure: (c) => c.manualRejects = true,
      );
      await pumpFiles(tester, c);
      await tapAction(tester, _continueKey);
      await pumpFakeUntil(
        tester,
        () => c.continueWifiCalls == 1,
        reason: 'manual continue attempted',
      );
      expect(
        find.byKey(const ValueKey(_errorKey)),
        findsOneWidget,
      );
      expect(
        find.text('未能开始继续导出：请确认已加入设备热点后重试。'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
      expect(actionEnabled(tester, _continueKey), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('manual wait throwing surfaces its own retry error', (
      tester,
    ) async {
      final progress = ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '未能自动连接设备热点，请手动加入「WiFi-test」',
        ssid: 'WiFi-test',
        password: '12345678',
        endpoint: _fakeEndpoint,
      );
      final c = fakeController(
        progress: progress,
        configure: (c) => c.manualThrows = true,
      );
      await pumpFiles(tester, c);
      await tapAction(tester, _continueKey);
      await pumpFakeUntil(
        tester,
        () => c.continueWifiCalls == 1,
        reason: 'manual continue attempted',
      );
      expect(find.byKey(const ValueKey(_errorKey)), findsOneWidget);
      expect(
        find.text('未能开始继续导出：请确认已加入设备热点后重试。'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
      expect(actionEnabled(tester, _continueKey), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('discard retries once after 500 ms when pending stays true', (
      tester,
    ) async {
      final c = fakeController(
        configure: (c) => c.discardLeavesPendingOnce = true,
      );
      await pumpFiles(tester, c);
      await tapAction(tester, _discardKey);
      await tester.pump(const Duration(milliseconds: 190));
      expect(c.discardCalls, 1);
      expect(c.pendingFlag, isTrue);
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
      expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      expect(c.discardCalls, 2);
      expect(c.pendingFlag, isFalse);
      expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
      expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('discard failures surface an error and allow manual retry', (
      tester,
    ) async {
      final c = fakeController(
        configure: (c) => c.discardFailuresRemaining = 2,
      );
      await pumpFiles(tester, c);
      await tapAction(tester, _discardKey);
      await tester.pump(const Duration(milliseconds: 190));
      expect(c.discardCalls, 1);
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump();
      expect(c.discardCalls, 2);
      final error = find.byKey(const ValueKey(_errorKey));
      expect(error, findsOneWidget);
      expect(
        find.descendant(
          of: error,
          matching: find.textContaining('未能丢弃续传计划'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
      expect(actionEnabled(tester, _discardKey), isTrue);
      expect(tester.takeException(), isNull);

      await tapAction(tester, _discardKey);
      await pumpFakeUntil(
        tester,
        () => c.discardCalls == 3 && !c.pendingFlag,
        reason: 'manual discard retry succeeds',
      );
      expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    for (final variant in const [
      (Size(640, 700), 1.0),
      (Size(764, 700), 1.0),
      (Size(900, 700), 1.0),
      (Size(1180, 760), 1.0),
      (Size(320, 560), 1.0),
      (Size(720, 560), 1.0),
      (Size(320, 560), 2.0),
      (Size(720, 560), 2.0),
    ]) {
      testWidgets(
        'pending banner fits and wraps at '
        '${variant.$1.width.toInt()}x${variant.$1.height.toInt()} / ${variant.$2}x',
        (tester) async {
          final c = fakeController();
          await pumpFiles(
            tester,
            c,
            size: variant.$1,
            scale: variant.$2,
          );
          final banner = find.byKey(const ValueKey(_bannerKey));
          expect(banner, findsOneWidget);
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('files-header-scroll')),
              matching: banner,
            ),
            findsOneWidget,
          );
          expect(
            find.ancestor(
              of: find.byKey(const ValueKey(_continueKey)),
              matching: find.byType(Wrap),
            ),
            findsWidgets,
          );
          for (final key in const [_continueKey, _discardKey]) {
            final action = find.byKey(ValueKey(key));
            await tester.ensureVisible(action);
            await tester.pump();
            expect(action.hitTestable(), findsOneWidget);
            expect(
              tester.getSize(action).height,
              greaterThanOrEqualTo(AppLayout.controlMd),
            );
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  });

  group('pending export banner with real controller', () {
    setUp(() async {
      await AppSettingsStore.debugDrainPendingWrites();
      try {
        if (await _root.settingsFile.exists()) {
          await _root.settingsFile.delete();
        }
      } catch (_) {}
      final exports = _root.exportsDir;
      if (await exports.exists()) await exports.delete(recursive: true);
      _wifi = _TestWifi();
      _ble = _ResumeBle();
    });

    tearDown(() async {
      await _wifi.close();
      await _ble.dispose();
      await AppSettingsStore.debugDrainPendingWrites();
      final exports = _root.exportsDir;
      try {
        if (await exports.exists()) await exports.delete(recursive: true);
      } catch (_) {}
    });

    Future<String> writeTarget(
      WidgetTester tester,
      int fileId, {
      int bytes = 160,
    }) async {
      final path = _root.exportPath(fileId);
      await tester.runAsync(() async {
        await Directory(_root.exportsDir.path).create(recursive: true);
        await File(path).writeAsBytes(
          List<int>.filled(bytes, 7),
          flush: true,
        );
      });
      return path;
    }

    _ResumeTestController makeController() {
      final c = _ResumeTestController(ble: _ble, wifi: _wifi);
      c
        ..connected = true
        ..encryptReady = true
        ..bound = true
        ..autoRealtime = false
        ..phase = AppPhase.ready;
      addTearDown(c.dispose);
      return c;
    }

    testWidgets(
      'done with remaining journal is actionable and discard clears it',
      (tester) async {
        const id = 1783922001;
        final path = await writeTarget(tester, id, bytes: 160);
        _wifi
          ..nextPlan = _planFor(id, 160)
          ..rawPaths = [path]
          ..awaitJoinMessage = '设备热点启动中…'
          ..waitResult = true;
        final c = makeController();
        await c.refreshPendingWifiExportForTesting();
        expect(c.hasPendingWifiExport, isTrue);
        await pumpFiles(tester, c);
        expect(
          find.byKey(const ValueKey(_bannerKey)),
          findsOneWidget,
        );

        await tapAction(tester, _continueKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.continuePendingBatchCalls == 1 &&
              c.exportProgress.phase == ExportPhase.done &&
              c.wifiExportVerified &&
              c.hasPendingWifiExport &&
              !actionPresent(tester, _cancelKey) &&
              actionPresent(tester, _discardKey) &&
              actionEnabled(tester, _discardKey),
          reason: 'continue finishes done while pending journal remains',
        );
        await settleReal(tester, rounds: 12);
        expect(c.exportProgress.phase, ExportPhase.done);
        expect(c.wifiExportVerified, isTrue);
        expect(c.hasPendingWifiExport, isTrue);
        expect(find.byKey(const ValueKey(_verifyingKey)), findsNothing);
        expect(actionEnabled(tester, _discardKey), isTrue);

        await tapAction(tester, _discardKey);
        await pumpRealUntil(
          tester,
          () => _wifi.discardCalls == 1 && !c.hasPendingWifiExport,
          reason: 'discard clears the remaining journal',
        );
        await settleReal(tester, rounds: 5);
        expect(_wifi.nextPlan, isNull);
        expect(c.hasPendingWifiExport, isFalse);
        expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'failed auto wait falls back to manual wait and all-rejected resume stays actionable',
      (tester) async {
        const id = 1783922002;
        _wifi
          ..nextPlan = _planFor(id, 160)
          ..rawPaths = const []
          ..awaitJoinMessage = '未能自动连接设备热点，请手动加入「WiFi-test」'
          ..awaitJoinStage = null
          ..waitResult = false;
        final c = makeController();
        await c.refreshPendingWifiExportForTesting();
        expect(c.hasPendingWifiExport, isTrue);
        await pumpFiles(tester, c);

        await tapAction(tester, _continueKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.waitCalls == 1 &&
              c.exportProgress.phase == ExportPhase.awaitJoin &&
              c.hasPendingWifiExport &&
              !actionPresent(tester, _cancelKey) &&
              actionPresent(tester, _continueKey) &&
              actionEnabled(tester, _continueKey),
          reason: 'auto wait returned into manual wait state',
        );
        await settleReal(tester, rounds: 10);
        expect(find.byKey(const ValueKey(_verifyingKey)), findsNothing);
        expect(find.textContaining('未能自动连接设备热点'), findsOneWidget);
        expect(find.textContaining('WiFi-test'), findsWidgets);
        expect(find.textContaining('12345678'), findsWidgets);
        expect(actionEnabled(tester, _continueKey), isTrue);
        expect(actionEnabled(tester, _discardKey), isTrue);
        expect(_wifi.continuePendingBatchCalls, 0);

        final beforePendingRefresh = _wifi.pendingBatchCalls;
        await tapAction(tester, _continueKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.continuePendingBatchCalls == 1 &&
              c.exportProgress.phase == ExportPhase.error &&
              c.wifiExportVerified &&
              c.hasPendingWifiExport &&
              !actionPresent(tester, _cancelKey) &&
              !actionPresent(tester, _verifyingKey) &&
              actionPresent(tester, _discardKey) &&
              actionEnabled(tester, _discardKey),
          reason: 'manual continue finished all-rejected resume',
        );
        await settleReal(tester, rounds: 15);
        expect(c.wifiExportSavedPaths, isEmpty);
        expect(c.exportProgress.error, '没有可用的导出文件，请重试');
        expect(c.hasPendingWifiExport, isTrue);
        expect(_wifi.pendingBatchCalls, greaterThan(beforePendingRefresh));
        expect(find.byKey(const ValueKey(_verifyingKey)), findsNothing);
        expect(
          find.textContaining('没有可用的导出文件，请重试'),
          findsWidgets,
        );
        expect(actionEnabled(tester, _discardKey), isTrue);

        await tapAction(tester, _discardKey);
        await pumpRealUntil(
          tester,
          () => _wifi.discardCalls == 1 && !c.hasPendingWifiExport,
          reason: 'discard clears the all-rejected plan',
        );
        await settleReal(tester, rounds: 5);
        expect(_wifi.nextPlan, isNull);
        expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'discard over an in-flight pending export is not swallowed by the 500 ms window',
      (tester) async {
        const id = 1783922003;
        _wifi
          ..nextPlan = _planFor(id, 160)
          ..rawPaths = const []
          ..awaitJoinMessage = '未能自动连接设备热点，请手动加入「WiFi-test」'
          ..awaitJoinStage = null
          ..waitResult = false;
        final cleanupGate = Completer<void>();
        _wifi.waitGate = cleanupGate;
        final c = makeController();
        await c.refreshPendingWifiExportForTesting();
        await pumpFiles(tester, c);

        await tapAction(tester, _continueKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.waitCalls == 1 &&
              c.exportProgress.phase == ExportPhase.awaitJoin &&
              actionPresent(tester, _bannerKey),
          reason: 'continue parked in waitForSoftApNetwork',
        );
        await tester.pump();
        expect(actionEnabled(tester, _discardKey), isTrue);
        expect(actionPresent(tester, _verifyingKey), isFalse);

        await tapAction(tester, _discardKey);
        await tester.pump(const Duration(milliseconds: 100));
        expect(_wifi.cancelCalls, 1);
        expect(_wifi.discardCalls, 0);
        expect(c.isWifiExportSession, isFalse);
        expect(c.exportProgress.phase, ExportPhase.idle);
        expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
        expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
        expect(find.byKey(const ValueKey(_verifyingKey)), findsNothing);
        expect(_wifi.nextPlan, isNotNull);

        await tester.pump(const Duration(milliseconds: 600));
        expect(_wifi.discardCalls, 0);
        expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
        expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
        expect(find.byKey(const ValueKey(_verifyingKey)), findsNothing);
        expect(tester.takeException(), isNull);

        cleanupGate.complete();
        await pumpRealUntil(
          tester,
          () => _wifi.discardCalls == 1 && !c.hasPendingWifiExport,
          reason: 'discard proceeds once the in-flight future completes',
        );
        await settleReal(tester, rounds: 5);
        expect(_wifi.cancelCalls, 1);
        expect(_wifi.nextPlan, isNull);
        expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'auto-join wait gates continue and releases into a single resume path',
      (tester) async {
        const id = 1783922004;
        _wifi
          ..nextPlan = _planFor(id, 160)
          ..rawPaths = const []
          ..awaitJoinMessage = '正在自动连接设备热点「WiFi-test」…'
          ..waitResult = false;
        final openGate = Completer<void>();
        _wifi.openGate = openGate;
        final c = makeController();
        await c.refreshPendingWifiExportForTesting();
        await pumpFiles(tester, c);

        await tapAction(tester, _continueKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.openCalls == 1 &&
              c.exportProgress.phase == ExportPhase.awaitJoin &&
              actionPresent(tester, _cancelKey) &&
              actionPresent(tester, _continueKey),
          reason: 'openSoftAp parked with auto-join progress',
        );
        await settleReal(tester, rounds: 5);
        expect(actionEnabled(tester, _continueKey), isFalse);
        expect(actionEnabled(tester, _cancelKey), isTrue);
        expect(actionEnabled(tester, _discardKey), isTrue);
        expect(_wifi.continuePendingBatchCalls, 0);
        expect(_wifi.transferFilesCalls, 0);

        openGate.complete();
        await pumpRealUntil(
          tester,
          () =>
              _wifi.waitCalls == 1 &&
              c.exportProgress.phase == ExportPhase.awaitJoin &&
              !actionPresent(tester, _cancelKey) &&
              actionPresent(tester, _continueKey) &&
              actionEnabled(tester, _continueKey),
          reason: 'openSoftAp releases into manual wait',
        );
        await settleReal(tester, rounds: 10);
        expect(_wifi.continuePendingBatchCalls, 0);
        expect(_wifi.transferFilesCalls, 0);

        await tapAction(tester, _continueKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.continuePendingBatchCalls == 1 &&
              c.wifiExportVerified &&
              c.exportProgress.phase == ExportPhase.error,
          reason: 'manual continue resumes the stored plan once',
        );
        await settleReal(tester, rounds: 10);
        expect(_wifi.openCalls, 1);
        expect(_wifi.continuePendingBatchCalls, 1);
        expect(_wifi.transferFilesCalls, 0);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'discard after an immediate wait failure cancels, receives idle and discards once',
      (tester) async {
        const id = 1783922005;
        _wifi.nextPlan = _planFor(id, 160);
        final c = makeController();
        await c.refreshPendingWifiExportForTesting();
        c.exportProgress = ExportProgress(
          phase: ExportPhase.awaitJoin,
          message: '未能自动连接设备热点，请手动加入「WiFi-test」',
          ssid: _wifi.endpoint.ssid,
          password: _wifi.endpoint.password,
          endpoint: _wifi.endpoint,
        );
        c.notifyListeners();
        await pumpFiles(tester, c);

        expect(find.text('上次导出未完成'), findsOneWidget);
        expect(actionEnabled(tester, _continueKey), isTrue);
        await tapAction(tester, _discardKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.cancelCalls == 1 &&
              _wifi.discardCalls == 1 &&
              !c.hasPendingWifiExport,
          reason: 'cancel then discard cleared the plan',
        );
        await settleReal(tester, rounds: 5);
        expect(c.exportProgress.phase, ExportPhase.idle);
        expect(c.isWifiExportSession, isFalse);
        expect(_wifi.nextPlan, isNull);
        expect(find.byKey(const ValueKey(_bannerKey)), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'cancel during an active auto wait only cancels and preserves the plan',
      (tester) async {
        const id = 1783922006;
        _wifi
          ..nextPlan = _planFor(id, 160)
          ..rawPaths = const []
          ..awaitJoinMessage = '正在自动连接设备热点「WiFi-test」…'
          ..waitResult = false;
        final waitGate = Completer<void>();
        _wifi.waitGate = waitGate;
        final c = makeController();
        await c.refreshPendingWifiExportForTesting();
        await pumpFiles(tester, c);

        await tapAction(tester, _continueKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.waitCalls == 1 &&
              actionPresent(tester, _cancelKey),
          reason: 'auto join busy in waitForSoftApNetwork',
        );
        await settleReal(tester, rounds: 5);
        expect(actionEnabled(tester, _continueKey), isFalse);
        expect(actionEnabled(tester, _cancelKey), isTrue);
        expect(actionEnabled(tester, _discardKey), isTrue);
        expect(_wifi.continuePendingBatchCalls, 0);

        await tapAction(tester, _cancelKey);
        await pumpRealUntil(
          tester,
          () =>
              _wifi.cancelCalls == 1 &&
              c.exportProgress.phase == ExportPhase.idle &&
              !c.isWifiExportSession,
          reason: 'cancel button cancelled the session',
        );
        await settleReal(tester, rounds: 10);
        expect(_wifi.discardCalls, 0);
        expect(_wifi.nextPlan, isNotNull);
        expect(c.hasPendingWifiExport, isTrue);
        expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
        expect(find.byKey(const ValueKey(_errorKey)), findsNothing);
        expect(_wifi.continuePendingBatchCalls, 0);

        waitGate.complete();
        await settleReal(tester, rounds: 15);
        expect(_wifi.discardCalls, 0);
        expect(_wifi.nextPlan, isNotNull);
        expect(c.hasPendingWifiExport, isTrue);
        expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

WifiExportPlan _planFor(int fileId, int payloadBytes) => WifiExportPlan(
  targetDir: _root.exportsDir.path,
  items: [WifiExportPlanItem(fileId: fileId, payloadBytes: payloadBytes)],
);

class _PendingFakeController extends RecorderController
    with DeviceTakeAuthority {
  _PendingFakeController() : super(loadPersistedState: false) {
    connected = true;
  }

  bool pendingFlag = true;
  bool continueRejects = false;
  bool continueThrows = false;
  bool manualRejects = false;
  bool manualThrows = false;
  Completer<void>? continueGate;
  Completer<void>? manualGate;
  int continuePendingCalls = 0;
  int continueWifiCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;
  int discardFailuresRemaining = 0;
  bool discardLeavesPendingOnce = false;
  bool discardAlwaysThrows = false;

  bool fakeRecordingPaused = false;
  bool fakeTakeMayBeOpen = false;
  bool fakeFileProcessingBusy = false;
  bool fakeBleBatch = false;
  bool fakeAutoTransfer = false;

  @override
  bool get hasPendingWifiExport => pendingFlag;

  @override
  bool get recordingPaused => fakeRecordingPaused;

  @override
  bool get deviceTakeMayBeOpen => fakeTakeMayBeOpen;

  @override
  bool get fileProcessingBusy => fakeFileProcessingBusy;

  @override
  bool get bleBatchDownloadActive => fakeBleBatch;

  @override
  bool get autoTransferActive => fakeAutoTransfer;

  @override
  Future<void> continuePendingWifiExport() async {
    continuePendingCalls++;
    final gate = continueGate;
    if (gate != null) await gate.future;
    if (continueThrows) throw StateError('refused');
    if (continueRejects) return;
    phase = AppPhase.busy;
    notifyListeners();
  }

  @override
  Future<List<String>> continueWifiExport() async {
    continueWifiCalls++;
    final gate = manualGate;
    if (gate != null) await gate.future;
    if (manualThrows) throw StateError('manual refused');
    if (manualRejects) return const [];
    wifiExportVerified = true;
    wifiExportSavedPaths = const ['/tmp/1700000000.wav'];
    exportProgress = exportProgress.copyWith(
      phase: ExportPhase.done,
      message: '已导出 1 个完整文件',
      savedPaths: wifiExportSavedPaths,
      clearError: true,
    );
    notifyListeners();
    return wifiExportSavedPaths;
  }

  @override
  Future<void> discardPendingWifiExport() async {
    discardCalls++;
    if (discardAlwaysThrows) throw StateError('discard failed');
    if (discardFailuresRemaining > 0) {
      discardFailuresRemaining--;
      throw StateError('discard failed');
    }
    if (discardLeavesPendingOnce) {
      discardLeavesPendingOnce = false;
      return;
    }
    pendingFlag = false;
    notifyListeners();
  }

  @override
  Future<void> cancelWifiExport() async {
    cancelCalls++;
    exportProgress = ExportProgress(
      phase: ExportPhase.idle,
      message: '已取消导出',
    );
    notifyListeners();
  }
}

class _ResumeTestController extends RecorderController {
  _ResumeTestController({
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

  int startScanCalls = 0;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> startScan() async {
    startScanCalls++;
  }

  @override
  Future<void> stopScan() async {}
}

class _ResumeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  int disconnectCalls = 0;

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
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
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

class _TestWifi extends WifiExportService {
  _TestWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final _progress = StreamController<ExportProgress>.broadcast();

  WifiExportPlan? nextPlan;
  List<String> rawPaths = const [];
  String awaitJoinMessage = '设备热点启动中…';
  WifiAutoJoinStage? awaitJoinStage = WifiAutoJoinStage.starting;
  bool waitResult = true;
  Completer<void>? openGate;
  Completer<void>? waitGate;
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int continuePendingBatchCalls = 0;
  int transferFilesCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    return nextPlan;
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
    _progress.add(
      ExportProgress(
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: endpoint.ssid,
        password: endpoint.password,
      ),
    );
    _progress.add(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: awaitJoinMessage,
        ssid: endpoint.ssid,
        password: endpoint.password,
        endpoint: endpoint,
        autoJoinStage: awaitJoinStage,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final gate = openGate;
    if (gate != null) await gate.future;
    if (onConfigured != null) await onConfigured();
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) async {
    transferFilesCalls++;
    return rawPaths;
  }

  @override
  Future<List<String>> continuePendingBatch({
    BeforeTeardownHook? beforeTeardown,
  }) async {
    continuePendingBatchCalls++;
    return rawPaths;
  }

  @override
  Future<void> discardPendingBatch() async {
    discardCalls++;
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
    final gate = waitGate;
    if (gate != null) await gate.future;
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
