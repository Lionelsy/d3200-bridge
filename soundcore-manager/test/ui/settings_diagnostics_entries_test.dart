// 设置页诊断入口（导出诊断包…、打开隔离目录）与自动连接热点开关。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:anker_recorder/platform/wifi_network_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

late AppTestRoot _root;
late File _settingsFile;
late File _bridgeLogFile;

const _diagnosticsGroup = ValueKey('settings-diagnostics-group');
const _transferGroup = ValueKey('settings-transfer-group');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_entries_');
    _settingsFile = await appTestSettingsFile();
    _bridgeLogFile = File('${_root.root.path}/bridge.log');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
    if (await _settingsFile.exists()) await _settingsFile.delete();
    if (await _bridgeLogFile.exists()) await _bridgeLogFile.delete();
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  SettingsControlsController newController() {
    final c = SettingsControlsController();
    addTearDown(c.dispose);
    return c;
  }

  Future<void> writeSettingsJson(
    WidgetTester tester,
    Map<String, Object?> json,
  ) async {
    await tester.runAsync(() async {
      await _settingsFile.parent.create(recursive: true);
      await _settingsFile.writeAsString(jsonEncode(json));
    });
  }

  Future<Map<String, dynamic>> readSettingsJson(WidgetTester tester) async {
    final raw = await tester.runAsync(() async {
      if (!await _settingsFile.exists()) return <String, dynamic>{};
      return jsonDecode(await _settingsFile.readAsString())
          as Map<String, dynamic>;
    });
    return raw ?? <String, dynamic>{};
  }

  Future<void> pumpSettings(
    WidgetTester tester,
    SettingsControlsController controller, {
    Size size = const Size(720, 4000),
    double scale = 1,
    bool passAutoJoinProbe = true,
    Future<bool> Function()? canAutoJoinProbe,
    Future<WifiNetworkStatus> Function()? wifiCapabilityProbe,
    Future<String?> Function()? pickDiagnosticsDirectory,
    Future<DiagnosticsExportResult> Function(String destinationPath)?
    exportDiagnosticsBundle,
    Future<Directory> Function()? quarantineDirectory,
    Future<bool> Function(String path)? openDirectoryPath,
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
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: SettingsScreen(
            key: UniqueKey(),
            bridgeLogFile: _bridgeLogFile,
            canAutoJoinProbe: passAutoJoinProbe
                ? (canAutoJoinProbe ?? () async => false)
                : null,
            wifiCapabilityProbe: wifiCapabilityProbe,
            pickDiagnosticsDirectory: pickDiagnosticsDirectory,
            exportDiagnosticsBundle: exportDiagnosticsBundle,
            quarantineDirectory: quarantineDirectory,
            openDirectoryPath: openDirectoryPath,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> settle(
    WidgetTester tester,
    bool Function() done, {
    required String reason,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) fail('等待超时：$reason');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    await tester.pump();
  }

  Future<void> settleControls(WidgetTester tester) async {
    await settle(
      tester,
      () =>
          find
              .byKey(const ValueKey('settings-notify-master'))
              .evaluate()
              .isNotEmpty &&
          find
              .byKey(const ValueKey('settings-monitor-idle-sleep'))
              .evaluate()
              .isNotEmpty &&
          find.text('正在读取服务配置…').evaluate().isEmpty,
      reason: '设置页异步加载完成',
    );
  }

  List<String> snackTexts(WidgetTester tester) => tester
      .widgetList<Text>(
        find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)),
      )
      .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
      .toList();

  List<String> indicatorTypesIn(WidgetTester tester, Finder container) => tester
      .widgetList(
        find.descendant(
          of: container,
          matching: find.byWidgetPredicate(
            (w) =>
                w is CircularProgressIndicator ||
                w is LinearProgressIndicator,
          ),
        ),
      )
      .map((w) => w.runtimeType.toString())
      .toList();

  // ── 自动连接设备热点 ───────────────────────────────────────────────

  WifiNetworkStatus namedStatus({String ssid = 'Home'}) =>
      WifiNetworkStatus(
        supported: true,
        poweredOn: true,
        ssidState: WifiSsidState.known,
        ssid: ssid,
        canDisassociate: true,
      );

  Finder joinModeControl() =>
      find.byKey(const ValueKey('settings-wifi-join-mode'));

  Set<WifiJoinMode> selectedJoinModes(WidgetTester tester) {
    final widget = tester.widget(joinModeControl());
    if (widget is SegmentedButton<WifiJoinMode>) return widget.selected;
    if (widget is PopupMenuButton<WifiJoinMode>) {
      return switch (widget.initialValue) {
        WifiJoinMode.auto => {WifiJoinMode.auto},
        WifiJoinMode.manual => {WifiJoinMode.manual},
        null => <WifiJoinMode>{},
      };
    }
    fail('unexpected join mode control: ${widget.runtimeType}');
  }

  testWidgets('自动连接热点：隐藏页签不探测，可见时探测一次，再次可见重新探测', (
    tester,
  ) async {
    var probes = 0;
    Future<WifiNetworkStatus> probe() async {
      probes++;
      return namedStatus();
    }

    final c = newController();
    final tab = ValueNotifier<int>(0);
    addTearDown(tab.dispose);
    tester.view.physicalSize = const Size(720, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          home: ValueListenableBuilder<int>(
            valueListenable: tab,
            builder: (context, index, _) => IndexedStack(
              index: index,
              children: [
                const SizedBox.shrink(),
                const SizedBox.shrink(),
                SettingsScreen(
                  key: const ValueKey('settings-tab-page'),
                  bridgeLogFile: _bridgeLogFile,
                  wifiCapabilityProbe: probe,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(probes, 0, reason: 'IndexedStack 中隐藏的设置页不得探测 Wi-Fi 能力');
    expect(
      find.byKey(const ValueKey('settings-auto-join-softap')),
      findsNothing,
    );

    tab.value = 2;
    await tester.pump();
    await settle(
      tester,
      () =>
          probes >= 1 &&
          find.byKey(const ValueKey('settings-auto-join-softap')).evaluate().isNotEmpty,
      reason: '可见后探测并渲染加入设备热点的方式',
    );
    expect(probes, 1);
    expect(find.text(AppL10n.current.settingsWifiCapabilityNamed), findsOneWidget);

    tab.value = 0;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(probes, 1, reason: '切回隐藏时不得重新探测');

    tab.value = 2;
    await tester.pump();
    await settle(
      tester,
      () => probes >= 2,
      reason: '再次可见时重新探测一次',
    );
    expect(probes, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('自动连接热点：能力未知 / 抛异常 / 默认未注入时仍渲染行且无动画', (
    tester,
  ) async {
    Future<void> expectRow(String label, Future<WifiNetworkStatus> Function()? probe, {bool passLegacy = true}) async {
      final c = newController();
      await pumpSettings(
        tester,
        c,
        canAutoJoinProbe: () async => false,
        wifiCapabilityProbe: probe,
        passAutoJoinProbe: passLegacy,
      );
      await settleControls(tester);
      final l = AppL10n.current;
      await settle(
        tester,
        () =>
            find.byKey(const ValueKey('settings-auto-join-softap')).evaluate().isNotEmpty &&
            find.text(l.settingsWifiCapabilityUnknown).evaluate().isNotEmpty,
        reason: '$label：能力未知仍渲染设置行',
      );
      expect(find.text(l.settingsWifiJoinModeTitle), findsOneWidget, reason: label);
      expect(joinModeControl(), findsOneWidget, reason: label);
      expect(
        indicatorTypesIn(tester, find.byKey(_transferGroup)),
        isEmpty,
        reason: '$label：不得出现循环动画指示器',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }

    await expectRow(
      'unsupported/unknown',
      () async => const WifiNetworkStatus.unknown(),
    );
    await expectRow(
      'throwing',
      () async => throw StateError('wifi probe failed'),
    );
    await expectRow('default mock', null, passLegacy: false);
  });

  testWidgets('自动连接热点：探测挂起时静态渲染，完成后更新副标题且无 Timer 残留', (
    tester,
  ) async {
    final gate = Completer<WifiNetworkStatus>();
    final c = newController();
    await pumpSettings(
      tester,
      c,
      wifiCapabilityProbe: () => gate.future,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final l = AppL10n.current;
    expect(find.byKey(const ValueKey('settings-auto-join-softap')), findsOneWidget);
    expect(joinModeControl(), findsOneWidget);
    expect(find.text(l.settingsWifiCapabilityUnknown), findsOneWidget);
    expect(
      indicatorTypesIn(tester, find.byKey(_transferGroup)),
      isEmpty,
      reason: '探测中不得出现循环动画指示器',
    );
    await tester.pumpAndSettle();
    gate.complete(namedStatus());
    await settle(
      tester,
      () => find.text(l.settingsWifiCapabilityNamed).evaluate().isNotEmpty,
      reason: '探测完成后副标题更新',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('自动连接热点：默认自动、分段控件可操作，副标题按能力快照五态显示', (
    tester,
  ) async {
    final l = AppL10n.current;
    final cases = <(WifiNetworkStatus, String)>[
      (namedStatus(), l.settingsWifiCapabilityNamed),
      (
        const WifiNetworkStatus(
          supported: true,
          poweredOn: true,
          ssidState: WifiSsidState.unnamed,
          canDisassociate: true,
        ),
        l.settingsWifiCapabilityUnnamed,
      ),
      (
        const WifiNetworkStatus(
          supported: true,
          poweredOn: true,
          ssidState: WifiSsidState.notAssociated,
          canDisassociate: true,
        ),
        l.settingsWifiCapabilityNotAssociated,
      ),
      (
        const WifiNetworkStatus(
          supported: true,
          poweredOn: false,
          ssidState: WifiSsidState.notAssociated,
          canDisassociate: true,
        ),
        l.settingsWifiCapabilityOff,
      ),
      (const WifiNetworkStatus.unknown(), l.settingsWifiCapabilityUnknown),
    ];
    for (final (status, expected) in cases) {
      final c = newController();
      await pumpSettings(
        tester,
        c,
        wifiCapabilityProbe: () async => status,
      );
      await settleControls(tester);
      await settle(
        tester,
        () => find.text(expected).evaluate().isNotEmpty,
        reason: '能力副标题 $expected',
      );
      expect(find.text(l.settingsWifiJoinModeTitle), findsOneWidget);
      expect(find.text(l.settingsWifiJoinModeAuto), findsWidgets);
      expect(find.text(l.settingsWifiJoinModeManual), findsWidgets);
      expect(joinModeControl(), findsOneWidget);
      expect(selectedJoinModes(tester), {WifiJoinMode.auto});
      final divider = tester.widget<Divider>(
        find.descendant(
          of: find.byKey(_transferGroup),
          matching: find.byType(Divider),
        ),
      );
      expect(divider.height, AppSpacing.xxl);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('自动连接热点：写入只改 wifiJoinMode，预置其它键保持不变', (
    tester,
  ) async {
    const preset = <String, Object?>{
      'autoRealtime': false,
      'audioProfile': 'far',
      'autoDeleteDeviceRecordings': true,
      'silentStart': true,
      'monitorSleepWhenIdle': false,
      'autoRestoreDefaultInput': true,
      'listPaneWidth': 360,
      'notifyLowBattery': false,
      'alertSoundEnabled': false,
    };
    await writeSettingsJson(tester, preset);
    final c = newController();
    await pumpSettings(
      tester,
      c,
      wifiCapabilityProbe: () async => namedStatus(),
    );
    await settleControls(tester);
    final l = AppL10n.current;
    await settle(
      tester,
      () =>
          find.byKey(const ValueKey('settings-auto-join-softap')).evaluate().isNotEmpty &&
          find.text(l.settingsWifiCapabilityNamed).evaluate().isNotEmpty,
      reason: '加入设备热点的方式渲染',
    );
    expect(selectedJoinModes(tester), {WifiJoinMode.auto});

    try {
      await tester.tap(
        find.descendant(
          of: joinModeControl(),
          matching: find.text(l.settingsWifiJoinModeManual),
        ),
      );
      await tester.pump();
      await settleSettingsWrites(tester);
      await tester.pump();

      final saved = await readSettingsJson(tester);
      expect(saved['wifiJoinMode'], 'manual');
      final rest = Map<String, dynamic>.of(saved)..remove('wifiJoinMode');
      expect(rest, preset);
      expect(selectedJoinModes(tester), {WifiJoinMode.manual});

      await tester.tap(
        find.descendant(
          of: joinModeControl(),
          matching: find.text(l.settingsWifiJoinModeAuto),
        ),
      );
      await tester.pump();
      await settleSettingsWrites(tester);
      await tester.pump();
      final savedAuto = await readSettingsJson(tester);
      expect(savedAuto.containsKey('wifiJoinMode'), isFalse,
          reason: '默认 auto 不落盘');
      expect(savedAuto, preset);
      expect(selectedJoinModes(tester), {WifiJoinMode.auto});
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('自动连接热点：预置 manual 显示手动；保存失败回滚并提示', (tester) async {
    await writeSettingsJson(tester, {'wifiJoinMode': 'manual'});
    final c = newController();
    await pumpSettings(
      tester,
      c,
      wifiCapabilityProbe: () async => namedStatus(),
    );
    await settleControls(tester);
    final l = AppL10n.current;
    await settle(
      tester,
      () =>
          find.byKey(const ValueKey('settings-auto-join-softap')).evaluate().isNotEmpty &&
          find.text(l.settingsWifiCapabilityNamed).evaluate().isNotEmpty,
      reason: '加入设备热点的方式渲染',
    );
    expect(selectedJoinModes(tester), {WifiJoinMode.manual});

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.runAsync(() async {
      if (await _settingsFile.exists()) await _settingsFile.delete();
    });
    final failed = newController();
    await pumpSettings(
      tester,
      failed,
      wifiCapabilityProbe: () async => namedStatus(),
    );
    await settleControls(tester);
    await settle(
      tester,
      () =>
          find.byKey(const ValueKey('settings-auto-join-softap')).evaluate().isNotEmpty &&
          find.text(l.settingsWifiCapabilityNamed).evaluate().isNotEmpty,
      reason: '失败用例的加入设备热点方式渲染',
    );
    expect(selectedJoinModes(tester), {WifiJoinMode.auto});
    AppSettingsStore.debugFileOverride = File(
      '${_root.root.path}/missing-dir/app_settings.json',
    );
    try {
      await tester.tap(
        find.descendant(
          of: joinModeControl(),
          matching: find.text(l.settingsWifiJoinModeManual),
        ),
      );
      await tester.pump();
      await settle(
        tester,
        () => snackTexts(tester).isNotEmpty,
        reason: '加入设备热点方式保存失败提示',
      );
      expect(snackTexts(tester).join('\n'), contains('保存失败'));
      expect(
        selectedJoinModes(tester),
        {WifiJoinMode.auto},
        reason: 'strict 写入失败必须回滚',
      );
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  // ── 导出诊断包… ────────────────────────────────────────────────────

  DiagnosticsExportResult fakeExportResult(String directory) =>
      DiagnosticsExportResult(
        path: p.join(directory, 'soundcore-diagnostics-20261215-120000.txt'),
        bytes: 2048,
        sections: const ['startup', 'audioInput', 'bridgeLog', 'asrLog'],
        redactions: 3,
      );

  testWidgets('导出诊断包：目录选择取消时静默返回', (tester) async {
    var pickCalls = 0;
    var exportCalls = 0;
    final c = newController();
    await pumpSettings(
      tester,
      c,
      pickDiagnosticsDirectory: () async {
        pickCalls++;
        return null;
      },
      exportDiagnosticsBundle: (destination) async {
        exportCalls++;
        return fakeExportResult(destination);
      },
    );
    await settleControls(tester);

    await tester.tap(
      find.byKey(const ValueKey('settings-export-diagnostics')),
    );
    await settle(tester, () => pickCalls == 1, reason: '目录选择被调用');

    expect(exportCalls, 0);
    expect(snackTexts(tester), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导出诊断包：成功提示包含文件名、字节数与已脱敏说明', (tester) async {
    final destination = p.join(_root.root.path, 'diag-out');
    String? received;
    final c = newController();
    await pumpSettings(
      tester,
      c,
      pickDiagnosticsDirectory: () async => destination,
      exportDiagnosticsBundle: (path) async {
        received = path;
        return fakeExportResult(path);
      },
    );
    await settleControls(tester);

    await tester.tap(
      find.byKey(const ValueKey('settings-export-diagnostics')),
    );
    await settle(
      tester,
      () => snackTexts(tester).isNotEmpty,
      reason: '导出成功提示',
    );

    expect(received, destination);
    final text = snackTexts(tester).join('\n');
    expect(text, contains('soundcore-diagnostics-20261215-120000.txt'));
    expect(
      text,
      matches(RegExp(r'2048|2\.0\s*KB|2\.0\s*KiB')),
      reason: '提示必须包含导出字节数',
    );
    expect(text, contains('已脱敏'));
    final button = find.byKey(
      const ValueKey('settings-export-diagnostics'),
    );
    expect(tester.widget<TextButton>(button).onPressed, isNotNull);
    expect(
      find.descendant(of: button, matching: find.text('导出诊断包…')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('导出诊断包：写入失败（FileSystemException 与其它异常）被捕获并提示', (
    tester,
  ) async {
    final destination = p.join(_root.root.path, 'diag-out');
    for (final error in <Object>[
      FileSystemException('disk full', destination),
      StateError('unexpected export failure'),
    ]) {
      final c = newController();
      await pumpSettings(
        tester,
        c,
        pickDiagnosticsDirectory: () async => destination,
        exportDiagnosticsBundle: (path) async => throw error,
      );
      await settleControls(tester);

      await tester.tap(
        find.byKey(const ValueKey('settings-export-diagnostics')),
      );
      await settle(
        tester,
        () => snackTexts(tester).isNotEmpty,
        reason: '导出失败提示',
      );

      final text = snackTexts(tester).join('\n');
      expect(
        text.contains('失败') || text.contains('无法'),
        isTrue,
        reason: '$error 必须转成失败提示',
      );
      expect(text, contains('诊断包'));
      expect(
        text,
        contains('写入权限'),
        reason: '失败提示需给出可操作的下一步',
      );
      expect(text, contains('文件夹'));
      expect(text, contains('重试'));
      final button = find.byKey(
        const ValueKey('settings-export-diagnostics'),
      );
      expect(tester.widget<TextButton>(button).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('导出诊断包：导出中禁用防双击并显示静态「正在导出…」，无动画', (
    tester,
  ) async {
    final destination = p.join(_root.root.path, 'diag-out');
    final gate = Completer<DiagnosticsExportResult>();
    var pickCalls = 0;
    var exportCalls = 0;
    final c = newController();
    await pumpSettings(
      tester,
      c,
      pickDiagnosticsDirectory: () async {
        pickCalls++;
        return destination;
      },
      exportDiagnosticsBundle: (path) {
        exportCalls++;
        return gate.future;
      },
    );
    await settleControls(tester);

    final group = find.byKey(_diagnosticsGroup);
    final button = find.byKey(const ValueKey('settings-export-diagnostics'));
    await tester.tap(button);
    await settle(tester, () => exportCalls == 1, reason: '导出调用开始');

    expect(tester.widget<TextButton>(button).onPressed, isNull);
    expect(
      find.descendant(of: button, matching: find.text('正在导出…')),
      findsOneWidget,
    );
    expect(
      indicatorTypesIn(tester, group),
      isEmpty,
      reason: '导出中不得用循环进度指示器',
    );
    await tester.tap(button, warnIfMissed: false);
    await tester.pump();
    expect(pickCalls, 1);
    expect(exportCalls, 1, reason: '导出中防双击');

    gate.complete(fakeExportResult(destination));
    await settle(
      tester,
      () => snackTexts(tester).isNotEmpty,
      reason: '导出完成提示',
    );
    expect(tester.widget<TextButton>(button).onPressed, isNotNull);
    expect(
      find.descendant(of: button, matching: find.text('导出诊断包…')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  // ── 打开隔离目录 ───────────────────────────────────────────────────

  testWidgets('打开隔离目录：目录不存在时提示且不创建、不调用 open', (tester) async {
    final missing = Directory(
      p.join(_root.root.path, 'not-created', '.quarantine'),
    );
    final openCalls = <String>[];
    final c = newController();
    await pumpSettings(
      tester,
      c,
      quarantineDirectory: () async => missing,
      openDirectoryPath: (path) async {
        openCalls.add(path);
        return true;
      },
    );
    await settleControls(tester);

    await tester.tap(
      find.byKey(const ValueKey('settings-open-quarantine')),
    );
    await settle(
      tester,
      () => snackTexts(tester).isNotEmpty,
      reason: '隔离目录不存在提示',
    );

    final text = snackTexts(tester).join('\n');
    expect(text, contains('尚未创建隔离目录'));
    expect(text, contains('录音编号重复'));
    expect(text, contains('旧文件'));
    expect(
      text,
      isNot(contains('编号复用')),
      reason: '不得向用户暴露内部术语',
    );
    expect(openCalls, isEmpty);
    expect(missing.existsSync(), isFalse, reason: '不得为打开动作强行创建目录');
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开隔离目录：目录存在时调用 open 一次并传入该路径', (tester) async {
    final dir = Directory(p.join(_root.root.path, 'quarantine-exists'));
    dir.createSync(recursive: true);
    final openCalls = <String>[];
    final c = newController();
    await pumpSettings(
      tester,
      c,
      quarantineDirectory: () async => dir,
      openDirectoryPath: (path) async {
        openCalls.add(path);
        return true;
      },
    );
    await settleControls(tester);

    await tester.tap(
      find.byKey(const ValueKey('settings-open-quarantine')),
    );
    await settle(tester, () => openCalls.isNotEmpty, reason: 'open 被调用');

    expect(openCalls, [dir.path]);
    expect(
      snackTexts(tester).any((text) => text.contains('无法打开隔离目录')),
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开隔离目录：open 返回失败或抛异常时给出失败提示', (tester) async {
    final dir = Directory(p.join(_root.root.path, 'quarantine-exists'));
    dir.createSync(recursive: true);
    for (final behavior in <Future<bool> Function(String)>[
      (_) async => false,
      (_) async => throw StateError('open failed'),
    ]) {
      final c = newController();
      await pumpSettings(
        tester,
        c,
        quarantineDirectory: () async => dir,
        openDirectoryPath: behavior,
      );
      await settleControls(tester);

      await tester.tap(
        find.byKey(const ValueKey('settings-open-quarantine')),
      );
      await settle(
        tester,
        () => snackTexts(tester).isNotEmpty,
        reason: '打开隔离目录失败提示',
      );
      final text = snackTexts(tester).join('\n');
      expect(text, contains('无法打开隔离目录'));
      expect(text, contains('重试'), reason: '失败提示需给出可操作的下一步');
      expect(text, contains('Finder'));
      expect(text, contains('.quarantine'));
      expect(tester.takeException(), isNull);
      final button = find.byKey(
        const ValueKey('settings-open-quarantine'),
      );
      expect(
        tester.widget<TextButton>(button).onPressed,
        isNotNull,
        reason: '失败后按钮仍可继续使用',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('打开隔离目录：默认路径是导出目录下的 .quarantine', (tester) async {
    final expected = Directory(p.join(_root.exportsDir.path, '.quarantine'));
    expected.createSync(recursive: true);
    final openCalls = <String>[];
    final c = newController();
    await pumpSettings(
      tester,
      c,
      openDirectoryPath: (path) async {
        openCalls.add(path);
        return true;
      },
    );
    await settleControls(tester);

    await tester.tap(
      find.byKey(const ValueKey('settings-open-quarantine')),
    );
    await settle(tester, () => openCalls.isNotEmpty, reason: '默认隔离目录被打开');

    expect(openCalls, [expected.path]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开隔离目录：解析目录抛异常时提示失败且不外抛', (tester) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      quarantineDirectory: () async => throw StateError('path unavailable'),
      openDirectoryPath: (_) async => true,
    );
    await settleControls(tester);

    await tester.tap(
      find.byKey(const ValueKey('settings-open-quarantine')),
    );
    await settle(
      tester,
      () => snackTexts(tester).isNotEmpty,
      reason: '隔离目录解析失败提示',
    );
    final text = snackTexts(tester).join('\n');
    expect(text, contains('隔离目录'));
    expect(text, contains('无法打开隔离目录'));
    expect(text, contains('重试'), reason: '失败提示需给出可操作的下一步');
    expect(text, contains('Finder'));
    expect(text, contains('.quarantine'));
    expect(tester.takeException(), isNull);
    final button = find.byKey(const ValueKey('settings-open-quarantine'));
    expect(
      tester.widget<TextButton>(button).onPressed,
      isNotNull,
      reason: '失败后按钮仍可继续使用',
    );
  });
}
