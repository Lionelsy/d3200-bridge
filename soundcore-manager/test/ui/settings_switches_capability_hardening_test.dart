// Settings-page switch capability and persistence hardening.
//
// Covers the real WAV switch click persisting an exact settings snapshot that
// preserves unrelated stored keys, the settingsReady gate, and the auto-join
// hotspot capability probe revision guard against stale late results.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/wifi_network_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

const _autoWavKey = 'settings-auto-wav';
const _autoJoinKey = 'settings-auto-join-softap';
const _transferGroupKey = 'settings-transfer-group';

late AppTestRoot _root;
late File _settingsFile;
late File _bridgeLogFile;

Future<void> _deleteSettingsArtifacts() async {
  for (final path in <String>[
    _settingsFile.path,
    '${_settingsFile.path}.tmp',
    '${_settingsFile.path}.legacy.bak',
    '${_settingsFile.path}.corrupt.bak',
  ]) {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }
}

Future<void> _writeSettingsJson(
  WidgetTester tester,
  Map<String, Object?> json,
) async {
  await tester.runAsync(() async {
    await _settingsFile.parent.create(recursive: true);
    await _settingsFile.writeAsString(jsonEncode(json));
  });
}

Future<Map<String, dynamic>> _readSettingsJson(WidgetTester tester) async {
  final raw = await tester.runAsync(() async {
    final type = await FileSystemEntity.type(
      _settingsFile.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file) return <String, dynamic>{};
    return jsonDecode(await _settingsFile.readAsString())
        as Map<String, dynamic>;
  });
  return raw ?? <String, dynamic>{};
}

Future<void> _settle(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<void> _settleControls(WidgetTester tester) async {
  await _settle(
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

Finder _switchOf(String key) => find.descendant(
  of: find.byKey(ValueKey(key)),
  matching: find.byType(Switch),
);

Finder _dividersIn(String groupKey) => find.descendant(
  of: find.byKey(ValueKey(groupKey)),
  matching: find.byType(Divider),
);

SettingsControlsController _newController() {
  final c = SettingsControlsController();
  addTearDown(c.dispose);
  return c;
}

Future<void> _pumpSettings(
  WidgetTester tester,
  SettingsControlsController controller, {
  Future<bool> Function()? canAutoJoinProbe,
  Future<WifiNetworkStatus> Function()? wifiCapabilityProbe,
}) async {
  tester.view.physicalSize = const Size(720, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        home: SettingsScreen(
          key: UniqueKey(),
          bridgeLogFile: _bridgeLogFile,
          canAutoJoinProbe: canAutoJoinProbe ?? () async => false,
          wifiCapabilityProbe: wifiCapabilityProbe,
        ),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_switches_');
    _settingsFile = _root.settingsFile;
    _bridgeLogFile = File('${_root.root.path}/bridge.log');
    AppSettingsStore.debugFileOverride = _settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    await _deleteSettingsArtifacts();
    if (await _bridgeLogFile.exists()) await _bridgeLogFile.delete();
  });

  tearDown(() async {
    clearSettingsSurfaceIsolation();
    await _deleteSettingsArtifacts();
  });

  testWidgets('WAV 开关真实点击落盘与 settingsReady 门控', (tester) async {
    const preset = <String, Object?>{
      'autoRestoreDefaultInput': true,
      'monitorSleepWhenIdle': false,
      'wifiJoinMode': 'manual',
      'listPaneWidth': 360,
    };
    await _writeSettingsJson(tester, preset);
    final c = _newController();
    await _pumpSettings(tester, c, canAutoJoinProbe: () async => false);
    await _settleControls(tester);
    await _settle(
      tester,
      () => find.byKey(const ValueKey(_autoWavKey)).evaluate().isNotEmpty,
      reason: 'WAV 开关渲染',
    );

    final wavSwitch = _switchOf(_autoWavKey);
    expect(tester.widget<Switch>(wavSwitch).value, isFalse);
    expect(tester.widget<Switch>(wavSwitch).onChanged, isNotNull);
    try {
      await tester.ensureVisible(wavSwitch);
      await tester.pump();
      await tester.tap(wavSwitch);
      await tester.pump();
      expect(c.autoGenerateWav, isTrue);
      expect(tester.widget<Switch>(wavSwitch).value, isTrue);
      await settleSettingsWrites(tester);
      await tester.pump();
      expect(await _readSettingsJson(tester), <String, dynamic>{
        'autoRealtime': true,
        'audioProfile': 'shirt',
        'autoDeleteDeviceRecordings': true,
        'autoGenerateWav': true,
        'autoRestoreDefaultInput': true,
        'monitorSleepWhenIdle': false,
        'wifiJoinMode': 'manual',
        'listPaneWidth': 360.0,
      });

      await tester.tap(wavSwitch);
      await tester.pump();
      expect(c.autoGenerateWav, isFalse);
      expect(tester.widget<Switch>(wavSwitch).value, isFalse);
      await settleSettingsWrites(tester);
      await tester.pump();
      expect(await _readSettingsJson(tester), <String, dynamic>{
        'autoRealtime': true,
        'audioProfile': 'shirt',
        'autoDeleteDeviceRecordings': true,
        'autoRestoreDefaultInput': true,
        'monitorSleepWhenIdle': false,
        'wifiJoinMode': 'manual',
        'listPaneWidth': 360.0,
      });
      expect(tester.takeException(), isNull);

      // settingsReady gate: disabled switch neither changes the controller
      // nor writes settings, then enables once the gate opens.
      await _unmount(tester);
      await tester.runAsync(_deleteSettingsArtifacts);
      await _writeSettingsJson(tester, const <String, Object?>{
        'wifiJoinMode': 'manual',
      });
      final gated = _newController()..settingsReadyValue = false;
      await _pumpSettings(tester, gated, canAutoJoinProbe: () async => false);
      await _settleControls(tester);
      final gatedSwitch = _switchOf(_autoWavKey);
      expect(tester.widget<Switch>(gatedSwitch).value, isFalse);
      expect(tester.widget<Switch>(gatedSwitch).onChanged, isNull);
      await tester.ensureVisible(gatedSwitch);
      await tester.pump();
      await tester.tap(gatedSwitch, warnIfMissed: false);
      await tester.pump();
      expect(gated.autoGenerateWav, isFalse);
      await settleSettingsWrites(tester);
      expect(await _readSettingsJson(tester), <String, dynamic>{
        'wifiJoinMode': 'manual',
      });
      expect(tester.widget<Switch>(gatedSwitch).value, isFalse);

      gated.settingsReadyValue = true;
      gated.debugNotify();
      await tester.pump();
      expect(tester.widget<Switch>(gatedSwitch).onChanged, isNotNull);
      expect(tester.widget<Switch>(gatedSwitch).value, isFalse);
      expect(tester.takeException(), isNull);
    } finally {
      await _unmount(tester);
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets('自动连接热点旧探测迟到不覆盖重显结果', (tester) async {
    tester.view.physicalSize = const Size(720, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final l = lookupAppLocalizations(const Locale('zh'));
    const named = WifiNetworkStatus(
      supported: true,
      poweredOn: true,
      ssidState: WifiSsidState.known,
      ssid: 'Home',
      canDisassociate: true,
    );
    const off = WifiNetworkStatus(
      supported: true,
      poweredOn: false,
      ssidState: WifiSsidState.notAssociated,
      canDisassociate: true,
    );

    // Scenario 1: the newest probe resolves first; a late stale probe must not
    // overwrite the subtitle or selection.
    var probeCalls = 0;
    final gates = <Completer<WifiNetworkStatus>>[];
    Future<WifiNetworkStatus> probe() {
      probeCalls++;
      final gate = Completer<WifiNetworkStatus>();
      gates.add(gate);
      return gate.future;
    }

    final c = _newController();
    final tab = ValueNotifier<int>(0);
    addTearDown(tab.dispose);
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
                  key: const ValueKey('settings-auto-join-page'),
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
    expect(probeCalls, 0);
    expect(find.byKey(const ValueKey(_autoJoinKey)), findsNothing);

    tab.value = 2;
    await tester.pump();
    await _settle(tester, () => probeCalls == 1, reason: '首次可见发起探测');
    expect(find.byKey(const ValueKey(_autoJoinKey)), findsOneWidget);
    expect(find.text(l.settingsWifiCapabilityUnknown), findsOneWidget);
    tab.value = 0;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    tab.value = 2;
    await tester.pump();
    await _settle(tester, () => probeCalls == 2, reason: '再次可见重新探测');

    gates[1].complete(named);
    await _settle(
      tester,
      () => find.text(l.settingsWifiCapabilityNamed).evaluate().isNotEmpty,
      reason: '新探测完成后更新副标题',
    );
    final control = find.byKey(const ValueKey('settings-wifi-join-mode'));
    expect(tester.widget(control), isA<SegmentedButton<WifiJoinMode>>());
    expect(
      tester.widget<SegmentedButton<WifiJoinMode>>(control).selected,
      {WifiJoinMode.auto},
    );
    expect(_dividersIn(_transferGroupKey), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Stale probe arrives late with a different result; revision guard drops it.
    gates[0].complete(off);
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    expect(find.text(l.settingsWifiCapabilityNamed), findsOneWidget);
    expect(find.text(l.settingsWifiCapabilityOff), findsNothing);
    expect(control, findsOneWidget);
    expect(tester.takeException(), isNull);

    await _unmount(tester);
    await tester.runAsync(_deleteSettingsArtifacts);

    // Scenario 2: an old probe completing while hidden cannot overwrite the
    // fresh row after it is shown again; the row stays rendered with unknown
    // status until the new probe resolves.
    var probeCalls2 = 0;
    final gates2 = <Completer<WifiNetworkStatus>>[];
    Future<WifiNetworkStatus> probe2() {
      probeCalls2++;
      final gate = Completer<WifiNetworkStatus>();
      gates2.add(gate);
      return gate.future;
    }

    final c2 = _newController();
    final tab2 = ValueNotifier<int>(0);
    addTearDown(tab2.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c2,
        child: MaterialApp(
          theme: AppTheme.light,
          home: ValueListenableBuilder<int>(
            valueListenable: tab2,
            builder: (context, index, _) => IndexedStack(
              index: index,
              children: [
                const SizedBox.shrink(),
                const SizedBox.shrink(),
                SettingsScreen(
                  key: const ValueKey('settings-auto-join-page-2'),
                  bridgeLogFile: _bridgeLogFile,
                  wifiCapabilityProbe: probe2,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(probeCalls2, 0);

    tab2.value = 2;
    await tester.pump();
    await _settle(tester, () => probeCalls2 == 1, reason: '场景二首次探测');
    tab2.value = 0;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // The first probe completes while the page is hidden.
    gates2[0].complete(named);
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    expect(find.byKey(const ValueKey(_autoJoinKey)), findsNothing);

    tab2.value = 2;
    await tester.pump();
    await _settle(tester, () => probeCalls2 == 2, reason: '场景二重显重新探测');
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    expect(find.byKey(const ValueKey(_autoJoinKey)), findsOneWidget);
    expect(
      find.text(l.settingsWifiCapabilityNamed),
      findsNothing,
      reason: '旧探测即使已成功也不能在重显后提前显示',
    );
    expect(find.text(l.settingsWifiCapabilityUnknown), findsOneWidget);

    gates2[1].complete(off);
    await _settle(
      tester,
      () => find.text(l.settingsWifiCapabilityOff).evaluate().isNotEmpty,
      reason: '第二次探测结果生效',
    );
    expect(find.byKey(const ValueKey(_autoJoinKey)), findsOneWidget);
    expect(find.byKey(const ValueKey(_transferGroupKey)), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });
}
