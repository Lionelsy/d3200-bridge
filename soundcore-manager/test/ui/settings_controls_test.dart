// 设置页新增控件：默认输入按钮、默认输入守护开关、音频监听休眠、提醒分组、
// 设备副本重校验弹窗与两张卡片 32 pt 分隔线。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

late AppTestRoot _root;
late File _settingsFile;
late File _bridgeLogFile;

const _diagnosticsGroup = ValueKey('settings-diagnostics-group');
const _pipelineGroup = ValueKey('settings-audio-pipeline-group');
const _notificationsGroup = ValueKey('settings-notifications-group');

const _notificationRows = <String, String>{
  'settings-notify-master': '启用提醒',
  'settings-notify-recording-disconnected': '录音意外中断',
  'settings-notify-low-battery': '设备电量低',
  'settings-notify-bridge-unhealthy': '桥接未就绪',
  'settings-notify-transcription-done': '后台转写完成',
  'settings-notify-input-guard-paused': '自动切回暂停',
  'settings-alert-sound': '提示音',
};

const _notificationSettingKeys = <String, String>{
  'settings-notify-master': 'systemNotificationsEnabled',
  'settings-notify-recording-disconnected': 'notifyRecordingDisconnected',
  'settings-notify-low-battery': 'notifyLowBattery',
  'settings-notify-bridge-unhealthy': 'notifyBridgeUnhealthy',
  'settings-notify-transcription-done': 'notifyTranscriptionDone',
  'settings-notify-input-guard-paused': 'notifyInputGuardPaused',
  'settings-alert-sound': 'alertSoundEnabled',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_controls_');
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

  SettingsControlsController newController() {
    final c = SettingsControlsController();
    addTearDown(c.dispose);
    return c;
  }

  Future<void> pumpSettings(
    WidgetTester tester,
    SettingsControlsController controller, {
    Size size = const Size(720, 4000),
    double scale = 1,
    SettingsCategory category = SettingsCategory.general,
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
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: SettingsScreen(
            key: UniqueKey(),
            initialCategory: category,
            bridgeLogFile: _bridgeLogFile,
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
      if (DateTime.now().isAfter(deadline)) {
        fail('等待超时：$reason');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    await tester.pump();
  }

  Future<void> settleControls(WidgetTester tester) async {
    await settle(tester, () {
      if (find
          .byKey(const ValueKey('settings-notify-master'))
          .evaluate()
          .isNotEmpty) {
        return true;
      }
      if (find
          .byKey(const ValueKey('settings-monitor-idle-sleep'))
          .evaluate()
          .isNotEmpty) {
        return true;
      }
      if (find
          .byKey(const ValueKey('settings-fix-default-input'))
          .evaluate()
          .isNotEmpty) {
        return true;
      }
      return find
              .byKey(const ValueKey('settings-asr-hub'))
              .evaluate()
              .isNotEmpty &&
          find.text('正在读取服务配置…').evaluate().isEmpty;
    }, reason: '设置页异步行加载完成');
  }

  Finder contentScrollable(String category) => find
      .descendant(
        of: find.byKey(ValueKey('settings-content-$category')),
        matching: find.byType(Scrollable),
      )
      .first;

  Finder switchOf(String key) => find.descendant(
    of: find.byKey(ValueKey(key)),
    matching: find.byType(Switch),
  );

  String rowText(WidgetTester tester, Key key) => tester
      .widgetList<Text>(
        find.descendant(of: find.byKey(key), matching: find.byType(Text)),
      )
      .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
      .join('\n');

  List<String> snackTexts(WidgetTester tester) => tester
      .widgetList<Text>(
        find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)),
      )
      .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
      .toList();

  Map<String, Object?> presetSettingsJson() => const AppSettings(
    autoRealtime: false,
    audioProfile: 'far',
    autoDeleteDeviceRecordings: false,
    autoDeleteNoticeSeen: true,
    pendingDeviceDeletes: [123],
    silentStart: true,
    hideOnClose: false,
    autoGenerateWav: true,
    systemNotificationsEnabled: false,
    notifyRecordingDisconnected: false,
    notifyLowBattery: false,
    notifyBridgeUnhealthy: false,
    notifyTranscriptionDone: false,
    notifyInputGuardPaused: false,
    alertSoundEnabled: false,
    autoRestoreDefaultInput: true,
    wifiJoinMode: WifiJoinMode.manual,
    listPaneWidth: 400,
  ).toJson();

  // ── 系统输入：设为默认输入按钮 ─────────────────────────────────────

  testWidgets('系统输入三态都常驻 32 pt「设为默认输入」按钮并贴内容列右缘', (tester) async {
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.audioDevice);
    await settleControls(tester);

    final button = find.byKey(const ValueKey('settings-fix-default-input'));
    final group = find.byKey(_pipelineGroup);
    final states = <(AudioInputStatus, String)>[
      (const AudioInputStatus.unknown(), '未检测'),
      (audioInputStatus(isDefault: true), 'soundcore Work'),
      (
        audioInputStatus(isDefault: false, defaultInputName: 'MacBook Pro 麦克风'),
        'MacBook Pro 麦克风（不是 soundcore Work）',
      ),
    ];
    for (final (status, expectedInput) in states) {
      c.updateAudioInputStatus(status);
      await tester.pump();

      expect(button, findsOneWidget, reason: '$status 下按钮仍常驻');
      expect(
        find.descendant(of: button, matching: find.text('设为默认输入')),
        findsOneWidget,
      );
      expect(tester.widget(button), isA<TextButton>());
      expect(
        tester.getSize(button).height,
        closeTo(AppLayout.controlMd, 0.5),
        reason: '$status 下行尾操作 32 pt',
      );
      expect(
        tester.getTopRight(button).dx,
        closeTo(tester.getTopRight(group).dx - AppSpacing.lg, 0.5),
        reason: '$status 下按钮右缘贴分组卡片内右缘',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('settings-input-system')),
          matching: find.text(expectedInput),
        ),
        findsOneWidget,
        reason: '$status 的系统输入显示沿用三态',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('settings-auto-restore-input')),
          matching: find.byType(Switch),
        ),
        findsOneWidget,
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('设为默认输入：点击中禁用防双击，成功给出确认提示', (tester) async {
    final c = newController();
    c.fixDefaultInputGate = Completer<void>();
    c.fixDefaultInputResult = true;
    await pumpSettings(tester, c, category: SettingsCategory.audioDevice);
    await settleControls(tester);

    final button = find.byKey(const ValueKey('settings-fix-default-input'));
    await tester.tap(button);
    await tester.pump();
    expect(c.fixDefaultInputCalls, 1);
    expect(
      tester.widget<TextButton>(button).onPressed,
      isNull,
      reason: '点击中按钮禁用防双击',
    );
    await tester.tap(button, warnIfMissed: false);
    await tester.pump();
    expect(c.fixDefaultInputCalls, 1);

    c.fixDefaultInputGate!.complete();
    await settle(tester, () => snackTexts(tester).isNotEmpty, reason: '成功提示出现');

    expect(tester.widget<TextButton>(button).onPressed, isNotNull);
    expect(
      snackTexts(tester).any((text) => text.contains('已设为默认输入：soundcore Work')),
      isTrue,
      reason: '成功提示必须说明已确认的默认输入',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('设为默认输入失败：提示已尝试打开系统设置并给出手动路径', (tester) async {
    final c = newController();
    c.fixDefaultInputResult = false;
    await pumpSettings(tester, c, category: SettingsCategory.audioDevice);
    await settleControls(tester);

    await tester.tap(find.byKey(const ValueKey('settings-fix-default-input')));
    await tester.pump();
    await settle(tester, () => snackTexts(tester).isNotEmpty, reason: '失败提示出现');

    final text = snackTexts(tester).join('\n');
    expect(text, contains('未能自动切换'));
    expect(text, contains('已尝试打开系统设置'));
    expect(text, contains('手动'));
    expect(text, contains('系统设置'));
    expect(text, contains('声音'));
    expect(text, contains('输入'));
    expect(text, contains('soundcore Work'));
    expect(tester.takeException(), isNull);
  });

  // ── 默认输入守护开关 ───────────────────────────────────────────────

  testWidgets('防止蓝牙耳机抢走麦克风：默认关，settingsReady 前禁用，文案说明适用范围', (tester) async {
    final c = newController()..settingsReadyValue = false;
    await pumpSettings(tester, c, category: SettingsCategory.audioDevice);
    await settleControls(tester);

    final row = find.byKey(const ValueKey('settings-auto-restore-input'));
    expect(
      find.descendant(of: find.byKey(_pipelineGroup), matching: row),
      findsOneWidget,
      reason: '守护开关属于音频链路组',
    );
    expect(
      find.descendant(of: row, matching: find.text('防止蓝牙耳机抢走麦克风')),
      findsOneWidget,
    );
    final sw = tester.widget<Switch>(switchOf('settings-auto-restore-input'));
    expect(sw.value, isFalse, reason: '默认关闭');
    expect(sw.onChanged, isNull, reason: 'settingsReady 之前必须禁用');

    final text = rowText(tester, const ValueKey('settings-auto-restore-input'));
    expect(text, contains('soundcore Work'));
    expect(text, contains('手动'));
    expect(text, contains('蓝牙耳机'));
    expect(text, contains('默认关闭'));
    expect(
      text.contains('戴上') || text.contains('摘下'),
      isTrue,
      reason: '说明必须写明耳机戴上/摘下的场景',
    );
    expect(text, isNot(contains('一定')));
    expect(text, contains('自动切回默认输入'), reason: '守护暂停提醒指名的设置项文案必须能在设置页找到');
    expect(text, contains('默认输入守护'));
    expect(text, isNot(contains('不会被抢回')), reason: '不得对未在真机验证的自动切回行为作绝对承诺');
    expect(text, contains('手动切换输入'));
    expect(text, contains('尝试自动切回'));
    expect(text, contains('取决于系统'));

    c.settingsReadyValue = true;
    c.debugNotify();
    await tester.pump();
    expect(
      tester.widget<Switch>(switchOf('settings-auto-restore-input')).onChanged,
      isNotNull,
      reason: 'settingsReady 后开关可用',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('防止蓝牙耳机抢走麦克风：点击调用 setter 并随通知刷新，in-flight 防双击', (tester) async {
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.audioDevice);
    await settleControls(tester);

    final swFinder = switchOf('settings-auto-restore-input');
    expect(tester.widget<Switch>(swFinder).value, isFalse);

    c.autoRestoreGate = Completer<void>();
    await tester.tap(swFinder);
    await tester.pump();
    expect(c.autoRestoreSets, [true]);
    expect(tester.widget<Switch>(swFinder).value, isFalse);

    await tester.tap(swFinder, warnIfMissed: false);
    await tester.pump();
    expect(c.autoRestoreSets, [true], reason: '写入中不得重复调用 setter');

    c.autoRestoreGate!.complete();
    await tester.pump();
    await tester.pump();
    expect(c.autoRestoreDefaultInput, isTrue);
    expect(
      tester.widget<Switch>(swFinder).value,
      isTrue,
      reason: 'controller notifyListeners 后开关显示新值',
    );
    expect(tester.takeException(), isNull);
  });

  // ── 空闲时暂停音频监听 ─────────────────────────────────────────────

  testWidgets('空闲时暂停音频监听：默认开、位于诊断组，文案写清收益代价与生效时机', (tester) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);

    final row = find.byKey(const ValueKey('settings-monitor-idle-sleep'));
    expect(
      find.descendant(of: find.byKey(_diagnosticsGroup), matching: row),
      findsOneWidget,
      reason: '空闲时暂停音频监听开关属于诊断组',
    );
    expect(
      find.descendant(of: row, matching: find.text('空闲时暂停音频监听')),
      findsOneWidget,
    );
    final sw = tester.widget<Switch>(switchOf('settings-monitor-idle-sleep'));
    expect(sw.value, isTrue, reason: '默认开启');
    expect(sw.onChanged, isNotNull);

    final text = rowText(tester, const ValueKey('settings-monitor-idle-sleep'));
    expect(text, isNot(contains('默认开启')));
    expect(text, contains('音频监听'));
    expect(text, contains('菜单栏'));
    expect(text, contains('麦克风'));
    expect(text, contains('指示灯'));
    expect(text, contains('熄灭'));
    expect(text, contains('延迟'));
    expect(text, contains('恢复'));
    expect(text, contains('等待监听恢复'));
    expect(text, contains('下次音频桥接启动'));
    expect(text, isNot(contains('一定')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('空闲时暂停音频监听：写入只改该键，预置的其它设置保持原值', (tester) async {
    final preset = presetSettingsJson();
    expect(
      preset.keys,
      containsAll(<String>[
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
        'autoDeleteNoticeSeen',
        'pendingDeviceDeletes',
        'silentStart',
        'hideOnClose',
        'autoGenerateWav',
        'systemNotificationsEnabled',
        'notifyRecordingDisconnected',
        'notifyLowBattery',
        'notifyBridgeUnhealthy',
        'notifyTranscriptionDone',
        'notifyInputGuardPaused',
        'alertSoundEnabled',
        'autoRestoreDefaultInput',
        'wifiJoinMode',
        'listPaneWidth',
      ]),
    );
    await writeSettingsJson(tester, preset);
    final c = newController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);
    expect(
      tester.widget<Switch>(switchOf('settings-monitor-idle-sleep')).value,
      isTrue,
    );

    try {
      await tester.tap(switchOf('settings-monitor-idle-sleep'));
      await tester.pump();
      await settleSettingsWrites(tester);
      await tester.pump();

      expect(
        tester.widget<Switch>(switchOf('settings-monitor-idle-sleep')).value,
        isFalse,
      );
      final saved = await readSettingsJson(tester);
      expect(saved['monitorSleepWhenIdle'], isFalse);
      final rest = Map<String, dynamic>.of(saved)
        ..remove('monitorSleepWhenIdle');
      expect(rest, preset, reason: '设置页不得用整份快照覆盖其它已保存的键');
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('空闲时暂停音频监听：预置 false 时加载后显示关', (tester) async {
    await writeSettingsJson(tester, {'monitorSleepWhenIdle': false});
    final c = newController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);

    expect(
      tester.widget<Switch>(switchOf('settings-monitor-idle-sleep')).value,
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('空闲时暂停音频监听：保存失败回滚并提示', (tester) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);

    AppSettingsStore.debugFileOverride = File(
      '${_root.root.path}/missing-dir/app_settings.json',
    );
    try {
      await tester.tap(switchOf('settings-monitor-idle-sleep'));
      await tester.pump();
      await settle(
        tester,
        () => snackTexts(tester).isNotEmpty,
        reason: '保存失败提示',
      );
      expect(snackTexts(tester).join('\n'), contains('保存失败'));
      expect(
        tester.widget<Switch>(switchOf('settings-monitor-idle-sleep')).value,
        isTrue,
        reason: '严格写入失败必须回滚开关值',
      );
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  // ── 提醒分组 ───────────────────────────────────────────────────────

  testWidgets('提醒分组：7 个开关默认全开、说明文字齐全，渲染前已 await ensureLoaded', (tester) async {
    var resolverCalls = 0;
    final notifications = SystemNotifications.test(
      settings: () {
        resolverCalls++;
        return const AppSettings();
      },
    );
    SystemNotifications.debugOverrideInstance(notifications);

    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.general);
    await settleControls(tester);

    expect(notifications.settingsLoaded, isTrue);
    expect(resolverCalls, greaterThanOrEqualTo(1));
    expect(find.byKey(_notificationsGroup), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(_notificationsGroup),
        matching: find.byType(Divider),
      ),
      findsNWidgets(_notificationRows.length - 1),
    );
    expect(find.text('提醒'), findsOneWidget);
    for (final entry in _notificationRows.entries) {
      final key = entry.key;
      final row = find.byKey(ValueKey(key));
      expect(
        find.descendant(of: find.byKey(_notificationsGroup), matching: row),
        findsOneWidget,
        reason: '$key 必须在提醒分组内',
      );
      expect(
        find.descendant(of: row, matching: find.text(entry.value)),
        findsOneWidget,
        reason: '$key 标题',
      );
      final sw = tester.widget<Switch>(switchOf(key));
      expect(sw.value, isTrue, reason: '$key 默认开启');
      expect(sw.onChanged, isNotNull, reason: '$key 默认可操作');
      expect(
        rowText(tester, ValueKey(key)).length,
        greaterThan(entry.value.length),
        reason: '$key 必须有说明文字',
      );
    }
    expect(
      rowText(tester, const ValueKey('settings-notify-master')),
      contains('应用内提醒'),
    );
    expect(
      rowText(tester, const ValueKey('settings-notify-master')),
      contains('提示音'),
    );
    final transcription = rowText(
      tester,
      const ValueKey('settings-notify-transcription-done'),
    );
    expect(transcription, contains('后台'));
    expect(transcription, contains('30 秒'));
    final guardPaused = rowText(
      tester,
      const ValueKey('settings-notify-input-guard-paused'),
    );
    expect(
      guardPaused,
      contains('防止蓝牙耳机抢走麦克风'),
      reason: '提醒分类副标题必须引用设置页可见的守护开关名称',
    );
    expect(guardPaused, isNot(contains('默认输入守护')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('总开关关闭后分类与提示音开关置灰但保留显示值', (tester) async {
    await writeSettingsJson(tester, {
      'systemNotificationsEnabled': false,
      'notifyLowBattery': false,
    });
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.general);
    await settleControls(tester);

    final master = tester.widget<Switch>(switchOf('settings-notify-master'));
    expect(master.value, isFalse);
    expect(master.onChanged, isNotNull, reason: '总开关必须还能重新打开');

    for (final entry in _notificationSettingKeys.entries) {
      if (entry.key == 'settings-notify-master') continue;
      final sw = tester.widget<Switch>(switchOf(entry.key));
      expect(sw.onChanged, isNull, reason: '总开关关闭时 ${entry.key} 必须置灰');
      expect(
        sw.value,
        entry.key == 'settings-notify-low-battery' ? isFalse : isTrue,
        reason: '${entry.key} 显示值保留各自持久化快照',
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('总开关切换只写 systemNotificationsEnabled，并禁用分类开关', (tester) async {
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.general);
    await settleControls(tester);

    try {
      await tester.tap(switchOf('settings-notify-master'));
      await tester.pump();
      await settleSettingsWrites(tester);
      await tester.pump();

      final saved = await readSettingsJson(tester);
      expect(saved['systemNotificationsEnabled'], isFalse);
      for (final other in _notificationSettingKeys.values) {
        if (other == 'systemNotificationsEnabled') continue;
        expect(saved.containsKey(other), isFalse, reason: '总开关写入不得触碰 $other');
      }
      expect(
        tester.widget<Switch>(switchOf('settings-notify-master')).value,
        isFalse,
      );
      for (final entry in _notificationSettingKeys.entries) {
        if (entry.key == 'settings-notify-master') continue;
        expect(
          tester.widget<Switch>(switchOf(entry.key)).onChanged,
          isNull,
          reason: '总开关保存成功后 ${entry.key} 置灰',
        );
        expect(tester.widget<Switch>(switchOf(entry.key)).value, isTrue);
      }
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('逐个切换分类/提示音：每次只写对应键', (tester) async {
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.general);
    await settleControls(tester);

    final toggled = <String>{};
    try {
      for (final entry in _notificationSettingKeys.entries) {
        if (entry.key == 'settings-notify-master') continue;
        await tester.tap(switchOf(entry.key));
        await tester.pump();
        await settleSettingsWrites(tester);
        await tester.pump();

        toggled.add(entry.value);
        final saved = await readSettingsJson(tester);
        for (final jsonKey in toggled) {
          expect(
            saved[jsonKey],
            isFalse,
            reason: '${entry.key} 落盘后 $jsonKey=false',
          );
        }
        for (final other in _notificationSettingKeys.values) {
          if (toggled.contains(other)) continue;
          expect(
            saved.containsKey(other),
            isFalse,
            reason: '${entry.key} 的写入不得触碰 $other',
          );
        }
        expect(tester.widget<Switch>(switchOf(entry.key)).value, isFalse);
      }
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('提醒开关预置部分关闭时正确回显，其它键保持', (tester) async {
    await writeSettingsJson(tester, {
      'notifyLowBattery': false,
      'notifyBridgeUnhealthy': false,
      'alertSoundEnabled': false,
    });
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.general);
    await settleControls(tester);

    expect(
      tester.widget<Switch>(switchOf('settings-notify-master')).value,
      isTrue,
    );
    expect(
      tester.widget<Switch>(switchOf('settings-notify-low-battery')).value,
      isFalse,
    );
    expect(
      tester.widget<Switch>(switchOf('settings-notify-bridge-unhealthy')).value,
      isFalse,
    );
    expect(
      tester.widget<Switch>(switchOf('settings-alert-sound')).value,
      isFalse,
    );
    for (final key in const [
      'settings-notify-recording-disconnected',
      'settings-notify-transcription-done',
      'settings-notify-input-guard-paused',
    ]) {
      expect(tester.widget<Switch>(switchOf(key)).value, isTrue, reason: key);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('提醒开关写入保留其它预置设置不变', (tester) async {
    const preset = <String, Object?>{
      'autoRealtime': false,
      'audioProfile': 'far',
      'autoDeleteDeviceRecordings': true,
      'silentStart': true,
      'monitorSleepWhenIdle': false,
      'autoRestoreDefaultInput': true,
      'wifiJoinMode': 'manual',
      'listPaneWidth': 360,
      'notifyLowBattery': false,
      'notifyBridgeUnhealthy': false,
      'alertSoundEnabled': false,
    };
    await writeSettingsJson(tester, preset);
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.general);
    await settleControls(tester);

    try {
      await tester.tap(switchOf('settings-alert-sound'));
      await tester.pump();
      await settleSettingsWrites(tester);
      await tester.pump();

      final saved = await readSettingsJson(tester);
      expect(
        saved.containsKey('alertSoundEnabled'),
        isFalse,
        reason: '打开后回到默认 true 不落盘',
      );
      final before = Map<String, dynamic>.of(Map<String, dynamic>.from(preset))
        ..remove('alertSoundEnabled');
      final after = Map<String, dynamic>.of(saved)..remove('alertSoundEnabled');
      expect(after, before);
      expect(
        tester.widget<Switch>(switchOf('settings-alert-sound')).value,
        isTrue,
      );
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('提醒开关保存失败：回滚并显示失败提示', (tester) async {
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.general);
    await settleControls(tester);

    AppSettingsStore.debugFileOverride = File(
      '${_root.root.path}/missing-dir/app_settings.json',
    );
    try {
      await tester.tap(switchOf('settings-alert-sound'));
      await tester.pump();
      await settle(
        tester,
        () => snackTexts(tester).isNotEmpty,
        reason: '提醒开关保存失败提示',
      );
      expect(snackTexts(tester).join('\n'), contains('保存失败'));
      final sw = tester.widget<Switch>(switchOf('settings-alert-sound'));
      expect(sw.value, isTrue, reason: '保存失败必须回滚');
      expect(sw.onChanged, isNotNull);
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('520 宽 2.0× 下提醒分组完整渲染、无溢出且开关槽仍 40×24', (tester) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.general,
      // Tall enough to build the notification group below the local ASR
      // model list at 2.0× text while still leaving scrollable extent.
      size: const Size(520, 9000),
      scale: 2,
    );
    await settleControls(tester);

    expect(tester.takeException(), isNull);
    final group = find.byKey(_notificationsGroup);
    final groupInnerRight = tester.getTopRight(group).dx - AppSpacing.lg;
    for (final key in _notificationRows.keys) {
      final slot = find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(AppSwitch),
      );
      expect(slot, findsOneWidget, reason: key);
      expect(tester.getSize(slot), const Size(40, 24), reason: key);
      expect(
        tester.getTopRight(slot).dx,
        closeTo(groupInnerRight, 0.5),
        reason: '$key 开关右缘贴分组卡片内右缘',
      );
    }
    await tester.drag(contentScrollable('general'), const Offset(0, -300));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  // ── 重新校验并删除设备副本 ─────────────────────────────────────────

  SettingsControlsController recheckController() {
    final c = newController();
    c.exportedPaths = const [
      '/tmp/1783917051_周会.opus',
      '/tmp/1783917051_周会.wav',
      '/tmp/1783917052.opus',
      '/tmp/1783917053_待删.opus',
      '/tmp/1783917054_已删.opus',
      '/tmp/1783917055_无决策.opus',
      '/tmp/1783917056_暂停.opus',
      '/tmp/not-a-recording.opus',
    ];
    c.deleteStatusById.addAll({
      1783917051: deleteStatus(
        DeviceDeleteStage.kept,
        DeviceDeleteReason.localIncomplete,
      ),
      1783917052: deleteStatus(
        DeviceDeleteStage.unknown,
        DeviceDeleteReason.awaitingConfirmation,
      ),
      1783917053: deleteStatus(
        DeviceDeleteStage.pending,
        DeviceDeleteReason.awaitingConfirmation,
      ),
      1783917054: deleteStatus(
        DeviceDeleteStage.deleted,
        DeviceDeleteReason.confirmed,
        localCopyConfirmed: true,
      ),
      1783917055: null,
      1783917056: deleteStatus(
        DeviceDeleteStage.kept,
        DeviceDeleteReason.pausedTake,
        localCopyConfirmed: true,
      ),
    });
    return c;
  }

  Future<void> openRecheckDialog(WidgetTester tester) async {
    final entry = find.byKey(const ValueKey('settings-device-recheck'));
    await tester.ensureVisible(entry);
    await tester.pump();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
  }

  Finder confirmDialogFinder() => find.ancestor(
    of: find.text('确认删除设备副本？'),
    matching: find.byType(AlertDialog),
  );

  Future<void> confirmRun(WidgetTester tester, int fileId) async {
    final run = find.byKey(ValueKey('device-recheck-run-$fileId'));
    await tester.ensureVisible(run);
    await tester.pump();
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.text('确认删除设备副本？'), findsOneWidget);
    await tester.tap(
      find.descendant(of: confirmDialogFinder(), matching: find.text('确认删除')),
    );
    // The controller call may still be gated; pump the dialog transition
    // without waiting for an in-flight animation that a pending future could
    // keep alive.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> tapDialogCancel(WidgetTester tester) async {
    await tester.tap(
      find.descendant(of: confirmDialogFinder(), matching: find.text('取消')),
    );
    await tester.pumpAndSettle();
  }

  String recheckResultText(WidgetTester tester, int fileId) {
    final text = tester.widget<Text>(
      find.byKey(ValueKey('device-recheck-result-$fileId')),
    );
    return text.data ?? text.textSpan?.toPlainText() ?? '';
  }

  testWidgets('设备副本重校验弹窗：只列 kept/unknown，去重 fileId，空列表有说明', (tester) async {
    final c = recheckController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);
    await openRecheckDialog(tester);

    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);

    expect(
      find.byKey(const ValueKey('device-recheck-row-1783917051')),
      findsOneWidget,
      reason: '同一 fileId 的多个路径去重为一行',
    );
    expect(
      find.byKey(const ValueKey('device-recheck-row-1783917052')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('device-recheck-row-1783917056')),
      findsOneWidget,
    );
    for (final hidden in const [1783917053, 1783917054, 1783917055]) {
      expect(
        find.byKey(ValueKey('device-recheck-row-$hidden')),
        findsNothing,
        reason: 'pending/deleted/null 不展示：$hidden',
      );
    }

    final row1 = find.byKey(const ValueKey('device-recheck-row-1783917051'));
    expect(
      find.descendant(of: row1, matching: find.text('周会')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row1, matching: find.text('本地副本未确认 · 设备副本已保留')),
      findsOneWidget,
      reason: '当前状态文案统一使用「设备副本」称呼',
    );

    final row2 = find.byKey(const ValueKey('device-recheck-row-1783917052'));
    expect(
      find.descendant(of: row2, matching: find.text('1783917052.opus')),
      findsOneWidget,
      reason: '可编辑标签为空时回退文件名',
    );
    expect(
      find.descendant(of: row2, matching: find.text('删除状态未知 · 设备副本可能仍在')),
      findsOneWidget,
    );
    for (final id in const [1783917051, 1783917052, 1783917056]) {
      expect(find.byKey(ValueKey('device-recheck-run-$id')), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('设备副本重校验弹窗：没有可重校验条目时显示空态', (tester) async {
    final c = newController()
      ..exportedPaths = const ['/tmp/1783917051_周会.opus'];
    c.deleteStatusById[1783917051] = deleteStatus(
      DeviceDeleteStage.pending,
      DeviceDeleteReason.awaitingConfirmation,
    );
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);
    await openRecheckDialog(tester);

    expect(find.byKey(const ValueKey('device-recheck-empty')), findsOneWidget);
    expect(find.text('没有可重新校验的设备副本。'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key as ValueKey<String>).value.startsWith('device-recheck-row-'),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('设备副本重校验：确认前取消不调用，确认后按结果展示三种文案', (tester) async {
    final c = recheckController();
    c.recheckResultById[1783917051] = const DeviceDeleteRecheckResult.deleted();
    c.recheckResultById[1783917052] =
        const DeviceDeleteRecheckResult.unavailable();
    c.recheckResultById[1783917056] = const DeviceDeleteRecheckResult.kept(
      DeviceDeleteReason.pausedTake,
    );
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);
    await openRecheckDialog(tester);

    // 取消确认：不调用 controller。
    final run1 = find.byKey(const ValueKey('device-recheck-run-1783917051'));
    await tester.ensureVisible(run1);
    await tester.pump();
    await tester.tap(run1);
    await tester.pumpAndSettle();
    expect(find.text('确认删除设备副本？'), findsOneWidget);
    final confirmDialog = confirmDialogFinder();
    expect(tester.widget<AlertDialog>(confirmDialog).scrollable, isTrue);
    final confirmText = tester
        .widgetList<Text>(
          find.descendant(of: confirmDialog, matching: find.byType(Text)),
        )
        .map((text) => text.data ?? '')
        .join('\n');
    expect(confirmText, contains('校验'));
    expect(confirmText, contains('本地副本'));
    expect(confirmText, contains('无法撤销'));
    final confirmLabelFinder = find.descendant(
      of: confirmDialog,
      matching: find.text('确认删除'),
    );
    final confirmLabel = tester.widget<Text>(confirmLabelFinder);
    var dangerColor = confirmLabel.style?.color == AppThemeColors.light.dangerText;
    if (!dangerColor) {
      final buttons = find.ancestor(
        of: confirmLabelFinder,
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      );
      if (buttons.evaluate().isNotEmpty) {
        final style = tester.widget<ButtonStyleButton>(buttons.first).style;
        dangerColor =
            style?.foregroundColor?.resolve(<WidgetState>{}) ==
            AppThemeColors.light.dangerText;
      }
    }
    expect(dangerColor, isTrue, reason: '确认删除按钮使用危险色');

    await tapDialogCancel(tester);
    expect(c.recheckCalls, isEmpty);

    // 确认删除：只调用一次；pending 期间不重复调用；结果持久显示。
    c.recheckGateById[1783917051] = Completer<void>();
    await confirmRun(tester, 1783917051);
    expect(c.recheckCalls, [1783917051]);
    final confirmButton = find.byKey(
      const ValueKey('device-recheck-run-1783917051'),
    );
    await tester.tap(confirmButton, warnIfMissed: false);
    await tester.pump();
    expect(c.recheckCalls, [1783917051]);
    c.recheckGateById[1783917051]!.complete();
    await tester.pump();
    await tester.pump();
    expect(recheckResultText(tester, 1783917051), '已删除设备副本');
    expect(
      find.byKey(const ValueKey('device-recheck-result-1783917051')),
      findsOneWidget,
    );

    // controller 后续通知不得丢失行结果。
    c.debugNotify();
    await tester.pump();
    expect(recheckResultText(tester, 1783917051), '已删除设备副本');

    // unavailable 文案。
    await confirmRun(tester, 1783917052);
    await tester.pump();
    await tester.pump();
    expect(
      recheckResultText(tester, 1783917052),
      '不可用：当前无法确认。请先连接设备、开启「用完自动清理设备录音」，并等待录音、导出或清理结束后重试',
    );

    // kept 文案：短句说明保留原因，不夸大本地副本状态。
    await confirmRun(tester, 1783917056);
    await tester.pump();
    await tester.pump();
    final keptText = recheckResultText(tester, 1783917056);
    expect(keptText, '保留：本次录音包含暂停');
    expect(keptText, isNot(contains('本地副本已确认')));
    expect(c.recheckCalls, [1783917051, 1783917052, 1783917056]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('设备副本重校验：controller 抛异常时显示不可用且不外抛', (tester) async {
    final c = newController();
    c.exportedPaths = const ['/tmp/1783917051_周会.opus'];
    c.deleteStatusById[1783917051] = deleteStatus(
      DeviceDeleteStage.unknown,
      DeviceDeleteReason.listTimeout,
    );
    c.throwingRecheckIds.add(1783917051);
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);
    await openRecheckDialog(tester);

    await confirmRun(tester, 1783917051);
    await tester.pump();
    await tester.pump();
    expect(
      recheckResultText(tester, 1783917051),
      '不可用：当前无法确认。请先连接设备、开启「用完自动清理设备录音」，并等待录音、导出或清理结束后重试',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('设备副本重校验弹窗：520x560 @2.0× 可滚动且不溢出', (tester) async {
    final c = recheckController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
      size: const Size(520, 560),
      scale: 2,
    );
    // 弹窗入口在存储组；窄窗里先滚动到它。
    final scrollable = contentScrollable('storageDiagnostics');
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('settings-device-recheck')),
      300,
      scrollable: scrollable,
      maxScrolls: 120,
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('settings-device-recheck')));
    await tester.pumpAndSettle();

    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);
    final lastRun = find.byKey(const ValueKey('device-recheck-run-1783917056'));
    await tester.ensureVisible(lastRun);
    await tester.pump();
    expect(lastRun, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // ── 两张卡片的 32 pt 分隔线与操作按钮 ──────────────────────────────

  testWidgets('两张卡片统一 32 pt 分隔线，六个操作 32 pt 贴右缘，自检移入音频组', (tester) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
    );
    await settleControls(tester);

    final storage = find.byKey(const ValueKey('settings-storage-group'));
    final storageRect = tester.getRect(storage);
    final diagnostics = find.byKey(_diagnosticsGroup);
    final diagnosticsRect = tester.getRect(diagnostics);

    bool isXxl(Divider d) => d.height == AppSpacing.xxl;

    // 存储卡片：四行三线，行序 auto-delete → auto-wav → 目录 → 清理。
    final storageDividers = find.descendant(
      of: storage,
      matching: find.byWidgetPredicate((w) => w is Divider && isXxl(w)),
    );
    expect(storageDividers, findsNWidgets(3), reason: '存储卡片三条 32 pt 分隔线');
    expect(
      find.descendant(of: storage, matching: find.byType(Divider)),
      findsNWidgets(3),
      reason: '分隔线统一为 32 pt 样式',
    );
    const storageRows = <String>[
      'settings-auto-delete',
      'settings-auto-wav',
      'settings-local-directory-row',
      'settings-device-cleanup-row',
    ];
    final storageRowFinders = [
      for (final key in storageRows) find.byKey(ValueKey(key)),
    ];
    for (var i = 0; i < storageRowFinders.length; i++) {
      expect(
        find.descendant(of: storage, matching: storageRowFinders[i]),
        findsOneWidget,
        reason: '${storageRows[i]} 在存储卡片内',
      );
      if (i > 0) {
        expect(
          tester.getTopLeft(storageRowFinders[i]).dy,
          greaterThan(tester.getTopLeft(storageRowFinders[i - 1]).dy),
          reason: '行顺序：${storageRows[i - 1]} → ${storageRows[i]}',
        );
      }
    }
    for (var i = 0; i < storageRowFinders.length - 1; i++) {
      final divider = storageDividers.at(i);
      final center = tester.getRect(divider).center.dy;
      expect(
        center - tester.getBottomLeft(storageRowFinders[i]).dy,
        closeTo(AppSpacing.lg, 0.5),
        reason: '${storageRows[i]} 底到分隔线中心 16 pt',
      );
      expect(
        tester.getTopLeft(storageRowFinders[i + 1]).dy - center,
        closeTo(AppSpacing.lg, 0.5),
        reason: '分隔线中心到 ${storageRows[i + 1]} 16 pt',
      );
    }

    // 诊断卡片：三行两线，行序 音频监听 → 桥接日志 → 故障诊断包。
    final diagnosticsDividers = find.descendant(
      of: diagnostics,
      matching: find.byWidgetPredicate((w) => w is Divider && isXxl(w)),
    );
    expect(diagnosticsDividers, findsNWidgets(2), reason: '诊断卡片两条 32 pt 分隔线');
    expect(
      find.descendant(of: diagnostics, matching: find.byType(Divider)),
      findsNWidgets(2),
      reason: '诊断卡片不再使用 1 pt 内缩分隔线',
    );
    const diagnosticsRows = <String>[
      'settings-monitor-idle-sleep',
      'settings-bridge-log-row',
      'settings-diagnostics-bundle-row',
    ];
    final diagnosticsRowFinders = [
      for (final key in diagnosticsRows) find.byKey(ValueKey(key)),
    ];
    for (var i = 0; i < diagnosticsRowFinders.length; i++) {
      expect(
        find.descendant(of: diagnostics, matching: diagnosticsRowFinders[i]),
        findsOneWidget,
        reason: '${diagnosticsRows[i]} 在诊断卡片内',
      );
      if (i > 0) {
        expect(
          tester.getTopLeft(diagnosticsRowFinders[i]).dy,
          greaterThan(tester.getTopLeft(diagnosticsRowFinders[i - 1]).dy),
          reason: '行顺序：${diagnosticsRows[i - 1]} → ${diagnosticsRows[i]}',
        );
      }
    }
    final monitor = diagnosticsRowFinders[0];
    final bridgeRow = diagnosticsRowFinders[1];
    final bundleRow = diagnosticsRowFinders[2];
    expect(
      tester.getTopLeft(bridgeRow).dy - tester.getBottomLeft(monitor).dy,
      closeTo(AppSpacing.xxl, 0.5),
      reason: '开关底到桥接日志行顶 32 pt',
    );
    expect(
      tester.getTopLeft(bundleRow).dy - tester.getBottomLeft(bridgeRow).dy,
      closeTo(AppSpacing.xxl, 0.5),
      reason: '桥接日志行底到故障诊断包行顶 32 pt',
    );
    for (var i = 0; i < diagnosticsRowFinders.length - 1; i++) {
      final divider = diagnosticsDividers.at(i);
      final center = tester.getRect(divider).center.dy;
      expect(
        center - tester.getBottomLeft(diagnosticsRowFinders[i]).dy,
        closeTo(AppSpacing.lg, 0.5),
        reason: '${diagnosticsRows[i]} 底到分隔线中心 16 pt',
      );
      expect(
        tester.getTopLeft(diagnosticsRowFinders[i + 1]).dy - center,
        closeTo(AppSpacing.lg, 0.5),
        reason: '分隔线中心到 ${diagnosticsRows[i + 1]} 16 pt',
      );
    }

    // 六个操作按钮：32 pt，各自贴所在行的最右缘（= 卡片内右缘）。
    final actions = <({String row, List<String> buttons, Rect cardRect})>[
      (
        row: 'settings-local-directory-row',
        buttons: const [
          'settings-open-exports-directory',
          'settings-open-quarantine',
        ],
        cardRect: storageRect,
      ),
      (
        row: 'settings-device-cleanup-row',
        buttons: const ['settings-device-recheck'],
        cardRect: storageRect,
      ),
      (
        row: 'settings-bridge-log-row',
        buttons: const ['settings-bridge-log-copy', 'settings-bridge-log-open'],
        cardRect: diagnosticsRect,
      ),
      (
        row: 'settings-diagnostics-bundle-row',
        buttons: const ['settings-export-diagnostics'],
        cardRect: diagnosticsRect,
      ),
    ];
    var actionCount = 0;
    for (final entry in actions) {
      final row = find.byKey(ValueKey(entry.row));
      for (var i = 0; i < entry.buttons.length; i++) {
        actionCount++;
        final key = entry.buttons[i];
        final button = find.byKey(ValueKey(key));
        expect(
          find.descendant(of: row, matching: button),
          findsOneWidget,
          reason: '$key 在 ${entry.row} 行内',
        );
        expect(
          tester.getSize(button).height,
          closeTo(AppLayout.controlMd, 0.5),
          reason: '$key 是 32 pt 操作',
        );
        if (i == entry.buttons.length - 1) {
          expect(
            tester.getTopRight(button).dx,
            closeTo(entry.cardRect.right - AppSpacing.lg, 0.5),
            reason: '$key 是 ${entry.row} 最右操作，贴卡片内右缘',
          );
        }
      }
    }
    expect(actionCount, 6, reason: '四个操作行共六个按钮');

    // 重校验入口只在存储卡片，导出诊断包只在诊断卡片。
    final recheck = find.byKey(const ValueKey('settings-device-recheck'));
    expect(find.descendant(of: storage, matching: recheck), findsOneWidget);
    expect(find.descendant(of: diagnostics, matching: recheck), findsNothing);
    final export = find.byKey(const ValueKey('settings-export-diagnostics'));
    expect(find.descendant(of: diagnostics, matching: export), findsOneWidget);
    expect(find.descendant(of: storage, matching: export), findsNothing);

    // 七条副标题统一使用次要色。
    for (final subtitle in const [
      '由本 App 开始并正常结束的录音，在 Mac 本地副本校验完整后会自动从设备删除；设备按键开始、暂停过或断连过的录音会保留，Mac 副本和文字稿不受影响。',
      '开启后，新录音会额外保存一份 48 kHz WAV（约 5.76 MB/分钟），占用更多存储空间。',
      '已导出的录音保存在本机；当新录音与旧录音编号重复时，被移出的旧文件会存放在隔离目录。',
      '列出仍留在设备上的录音副本，重新校验后可逐条删除；Mac 本地副本会保留。',
      '空闲时暂停后台音频监听，通常可让菜单栏的麦克风指示灯熄灭；极少数情况下开始录音会短暂延迟，等待监听恢复。下次音频桥接启动后生效。',
      '导出已脱敏的诊断信息，便于排查音频、连接或转写问题。',
    ]) {
      final finder = find.text(subtitle);
      expect(finder, findsOneWidget, reason: subtitle);
      expect(
        tester.widget<Text>(finder).style?.color,
        AppColors.textSecondary,
        reason: '副标题使用次要色：$subtitle',
      );
    }
    final bridgeSubtitle = find.textContaining(RegExp('音频桥接重启|还没有日志'));
    expect(bridgeSubtitle, findsOneWidget);
    expect(
      tester.widget<Text>(bridgeSubtitle).style?.color,
      AppColors.textSecondary,
      reason: '桥接日志副标题使用次要色',
    );

    // 试音自检已从诊断卡片移到音频与设备分类的录音声场组。
    expect(
      find.descendant(
        of: diagnostics,
        matching: find.byKey(const ValueKey('settings-self-test')),
      ),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('settings-nav-audioDevice')));
    await tester.pumpAndSettle();
    final profileGroup = find.byKey(
      const ValueKey('settings-audio-profile-group'),
    );
    final selfTest = find.byKey(const ValueKey('settings-self-test'));
    expect(
      find.descendant(of: profileGroup, matching: selfTest),
      findsOneWidget,
      reason: '试音自检在录音声场组内',
    );
    expect(
      tester.getSize(selfTest).height,
      closeTo(AppLayout.controlMd, 0.5),
      reason: '试音自检保持 32 pt 操作',
    );
    expect(
      tester.getTopRight(selfTest).dx,
      closeTo(tester.getTopRight(profileGroup).dx - AppSpacing.lg, 0.5),
      reason: '试音自检贴分组卡片内右缘',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('存储与诊断 400 宽 2.0×：四行操作堆叠可达、右对齐且不溢出（中文目录两按钮同一行）', (tester) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      category: SettingsCategory.storageDiagnostics,
      // Narrow enough that every action row must stack at 2.0× text.
      size: const Size(400, 9000),
      scale: 2,
    );
    await settleControls(tester);

    final storage = find.byKey(const ValueKey('settings-storage-group'));
    final storageRect = tester.getRect(storage);
    final diagnostics = find.byKey(_diagnosticsGroup);
    final diagnosticsRect = tester.getRect(diagnostics);
    const directoryButtons = <String>[
      'settings-open-exports-directory',
      'settings-open-quarantine',
    ];
    const bridgeLogButtons = <String>[
      'settings-bridge-log-copy',
      'settings-bridge-log-open',
    ];
    final rows =
        <
          ({
            String row,
            List<String> buttons,
            String subtitle,
            Finder owner,
            Rect ownerRect,
          })
        >[
          (
            row: 'settings-local-directory-row',
            buttons: directoryButtons,
            subtitle: '已导出的录音保存在本机；当新录音与旧录音编号重复时，被移出的旧文件会存放在隔离目录。',
            owner: storage,
            ownerRect: storageRect,
          ),
          (
            row: 'settings-device-cleanup-row',
            buttons: const ['settings-device-recheck'],
            subtitle: '列出仍留在设备上的录音副本，重新校验后可逐条删除；Mac 本地副本会保留。',
            owner: storage,
            ownerRect: storageRect,
          ),
          (
            row: 'settings-bridge-log-row',
            buttons: bridgeLogButtons,
            subtitle: '还没有日志；音频桥接启动后会自动生成',
            owner: diagnostics,
            ownerRect: diagnosticsRect,
          ),
          (
            row: 'settings-diagnostics-bundle-row',
            buttons: const ['settings-export-diagnostics'],
            subtitle: '导出已脱敏的诊断信息，便于排查音频、连接或转写问题。',
            owner: diagnostics,
            ownerRect: diagnosticsRect,
          ),
        ];
    var buttonCount = 0;
    for (final entry in rows) {
      final row = find.byKey(ValueKey(entry.row));
      expect(
        find.descendant(of: entry.owner, matching: row),
        findsOneWidget,
        reason: '${entry.row} 在所属卡片内',
      );
      final subtitle = find.descendant(
        of: row,
        matching: find.text(entry.subtitle),
      );
      expect(subtitle, findsOneWidget, reason: entry.row);
      final rowW = tester.getSize(row).width;
      final buttons = [
        for (final key in entry.buttons) find.byKey(ValueKey(key)),
      ];
      final first = buttons.first;
      expect(
        tester.getTopLeft(first).dy - tester.getBottomLeft(subtitle).dy,
        closeTo(AppSpacing.xs, 0.5),
        reason: '${entry.row} 2.0× 堆叠：首个按钮在说明下方 4 pt',
      );
      for (var i = 0; i < buttons.length; i++) {
        buttonCount++;
        final key = entry.buttons[i];
        final rect = tester.getRect(buttons[i]);
        expect(rect.left, greaterThanOrEqualTo(entry.ownerRect.left - 0.5));
        expect(rect.right, lessThanOrEqualTo(entry.ownerRect.right + 0.5));
        expect(
          tester.getSize(buttons[i]).height,
          closeTo(36, 0.5),
          reason: '$key 2× 单行 36 pt，不裁切',
        );
        expect(
          tester.getSize(buttons[i]).width,
          lessThanOrEqualTo(rowW + 0.01),
          reason: '$key 宽度不超过行宽',
        );
      }
      final wrap = tester.widget<Wrap>(
        find.ancestor(of: first, matching: find.byType(Wrap)).first,
      );
      expect(wrap.alignment, WrapAlignment.end);
      expect(wrap.spacing, AppSpacing.xs);
      expect(wrap.runSpacing, AppSpacing.sm);
      expect(
        tester.getTopRight(buttons.last).dx,
        closeTo(entry.ownerRect.right - AppSpacing.lg, 0.5),
        reason: '${entry.row} 最后按钮贴卡片内右缘',
      );
    }
    expect(buttonCount, 6, reason: '四个操作行共六个按钮');

    // 中文 2.0× 下目录两颗与桥接日志两颗各占同一行（112+4+112、242+4+60 ≤ 320）。
    final directoryTops = <double>[
      for (final key in directoryButtons)
        tester.getTopLeft(find.byKey(ValueKey(key))).dy,
    ];
    expect(
      directoryTops.toSet().length,
      1,
      reason: '中文目录两按钮仍在同一行（112+4+112 ≤ 320）',
    );
    expect(
      tester
          .getSize(
            find.byKey(const ValueKey('settings-open-exports-directory')),
          )
          .width,
      closeTo(112, 0.5),
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey('settings-open-quarantine')))
          .width,
      closeTo(112, 0.5),
    );
    final bridgeLogTops = <double>[
      for (final key in bridgeLogButtons)
        tester.getTopLeft(find.byKey(ValueKey(key))).dy,
    ];
    expect(
      bridgeLogTops.toSet().length,
      1,
      reason: '中文桥接日志两按钮仍在同一行（242+4+60 ≤ 320）',
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey('settings-bridge-log-copy')))
          .width,
      closeTo(242, 0.5),
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey('settings-bridge-log-open')))
          .width,
      closeTo(60, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('「音频链路」只新增默认输入按钮与守护开关，其余仍为只读信息行', (tester) async {
    final c = newController();
    await pumpSettings(tester, c, category: SettingsCategory.audioDevice);
    await settleControls(tester);

    final pipeline = find.byKey(_pipelineGroup);
    expect(
      find.descendant(of: pipeline, matching: find.byType(InfoRow)),
      findsNWidgets(7),
    );
    expect(
      find.descendant(of: pipeline, matching: find.byType(Divider)),
      findsNWidgets(7),
      reason: '六个既有信息行分隔线 + 守护开关前的 1 条分隔线',
    );
    expect(
      find.descendant(
        of: pipeline,
        matching: find.byKey(const ValueKey('settings-fix-default-input')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: pipeline,
        matching: find.byKey(const ValueKey('settings-auto-restore-input')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: pipeline,
        matching: find.byKey(const ValueKey('settings-self-test')),
      ),
      findsNothing,
    );
    final interactive = find.descendant(
      of: pipeline,
      matching: find.byWidgetPredicate(
        (w) =>
            w is Switch ||
            w is IconButton ||
            w is ButtonStyleButton ||
            w is SegmentedButton ||
            w is Slider ||
            w is Checkbox ||
            w is Radio ||
            w is TextField,
      ),
    );
    expect(
      interactive,
      findsNWidgets(2),
      reason: '除默认输入按钮与守护开关外，音频链路组不得出现其它交互控件',
    );
    expect(tester.takeException(), isNull);
  });
}
