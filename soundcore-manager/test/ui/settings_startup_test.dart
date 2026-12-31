// 设置页「启动与窗口」分组：三开关渲染、点击通道、登录项五态与保存失败反馈。
//
// 被测实现：
//   * lib/ui/screens/settings_screen.dart 的 _StartupSection（分组 key、开关、
//     状态行、requiresApproval 的打开登录项入口、error 的重试、灰显条件）；
//   * lib/state/recorder_controller.dart 的 refreshLoginItemStatus /
//     setLaunchAtLogin / setSilentStart / setHideOnClose（系统状态唯一真值、
//     严格保存失败回滚）；
//   * lib/platform/login_item_service.dart 与 window_preferences_service.dart
//     的通道契约。
//
// 本文件不会注册真实登录项、不会触碰真实窗口：两个平台服务都通过
// RecorderController 的 @visibleForTesting 构造参数注入 fake。设置保存写入
// installAppTestRoot 的隔离目录；保存失败用例把 AppSettingsStore.debugFileOverride
// 指向不存在的目录，让 strict 保存真的抛错并验证回滚。
//
// 只验证 Dart 契约，不声称 SMAppService / NSWindow 的真机行为已验证。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_surface_isolation.dart';

// 「启动与窗口」分组与三个开关的公开 key。
const _startupGroup = ValueKey('settings-startup-group');
const _launchAtLogin = ValueKey('settings-launch-at-login');
const _silentStart = ValueKey('settings-silent-start');
const _hideOnClose = ValueKey('settings-hide-on-close');

// 「录音存储与保留」组内两行的公开 key（组内已不止一个 Switch）。
const _autoDelete = ValueKey('settings-auto-delete');
const _autoWav = ValueKey('settings-auto-wav');

// 登录项状态行 / 操作入口的公开 key。
const _loginStatus = ValueKey('settings-login-item-status');
const _loginDetail = ValueKey('settings-login-item-detail');
const _loginApproval = ValueKey('settings-login-item-approval');
const _openLoginItems = ValueKey('settings-open-login-items');
const _retryLoginItem = ValueKey('settings-login-item-retry');
const _refreshLoginItem = ValueKey('settings-login-item-refresh');

late AppTestRoot _root;
late File _settingsFile;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installSettingsSurfaceIsolation);

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_startup_');
    _settingsFile = await appTestSettingsFile();
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  testWidgets('渲染「启动与窗口」分组：三个开关与各自说明', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final window = _FakeWindowPreferencesService();
    final c = await _pumpSettings(
      tester,
      loginItem: login,
      windowPreferences: window,
    );

    expect(find.byKey(_startupGroup), findsOneWidget);
    expect(find.text('启动与窗口'), findsOneWidget);

    // Three switches, each with its own title and explanatory subtitle.
    for (final title in const ['登录时自动启动', '静默启动', '关闭窗口时隐藏到菜单栏']) {
      expect(
        _inStartup(title),
        findsOneWidget,
        reason: '「启动与窗口」必须渲染开关「$title」',
      );
    }
    for (final subtitle in const [
      '登录 macOS 后自动在菜单栏启动（使用系统登录项）。',
      '启动后只显示菜单栏图标，不自动打开主窗口。仍可从菜单栏打开工作台。',
      '点关闭按钮时隐藏主窗口，App 和菜单栏图标继续运行。',
    ]) {
      expect(
        _inStartup(subtitle),
        findsOneWidget,
        reason: '开关说明必须可见：$subtitle',
      );
    }

    // Values: login item follows the system state; both window preferences
    // expose the documented defaults (silent off, hide-on-close on).
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).value, isTrue);
    expect(tester.widget<Switch>(_switch(_silentStart)).value, isFalse);
    expect(tester.widget<Switch>(_switch(_hideOnClose)).value, isTrue);
    expect(c.silentStart, isFalse);
    expect(c.hideOnClose, isTrue);

    // Opening the settings page only reads the login-item status: no register
    // request, no window-channel call.
    expect(login.setRequests, isEmpty);
    expect(window.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('requiresApproval：显示等待允许，并提供打开登录项设置入口', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(
        status: LoginItemStatus.requiresApproval,
        detail: '系统已登记本 App',
      ),
    );
    final c = await _pumpSettings(tester, loginItem: login);

    expect(_textOf(tester, _loginStatus), '已注册，等待系统允许');
    expect(find.byKey(_loginApproval), findsOneWidget);
    expect(
      _inStartup('系统已登记，但还需要允许本 App。请打开登录项设置并开启本 App。'),
      findsOneWidget,
      reason: 'waiting-for-approval 必须给出可执行的下一步',
    );
    final sw = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(sw.value, isTrue, reason: '已登记但等待允许在 UI 上视为开');
    expect(sw.onChanged, isNotNull, reason: 'requiresApproval 仍允许关闭');

    // The explicit entry hands the request to the system.
    await tester.tap(find.byKey(_openLoginItems));
    await tester.pump();
    await _settle(tester, () => login.openCalls == 1, reason: '打开登录项设置');
    expect(find.byType(SnackBar), findsNothing, reason: '成功交给系统不弹失败提示');

    // A failed hand-off must explain the manual path instead of pretending
    // the settings window opened.
    login.openResult = false;
    await tester.tap(find.byKey(_openLoginItems));
    await tester.pump();
    await _settle(
      tester,
      () => find.textContaining('无法打开登录项设置').evaluate().isNotEmpty,
      reason: '打开登录项设置失败的提示',
    );
    expect(find.textContaining('无法打开登录项设置'), findsOneWidget);
    expect(c.loginItemState?.status, LoginItemStatus.requiresApproval);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unsupported：开关灰显并给出手动路径，点击不发注册请求', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(
        status: LoginItemStatus.unsupported,
        detail: '当前构建未提供登录项控制；请在「系统设置 → 通用 → 登录项」中手动添加本 App。',
      ),
    );
    await _pumpSettings(tester, loginItem: login);

    expect(_textOf(tester, _loginStatus), '当前环境不支持自动设置');
    expect(find.byKey(_loginDetail), findsOneWidget);
    expect(find.textContaining('手动添加本 App'), findsOneWidget);

    final sw = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(sw.value, isFalse);
    expect(sw.onChanged, isNull, reason: 'unsupported 必须灰显');
    expect(find.byKey(_retryLoginItem), findsNothing);
    expect(find.byKey(_openLoginItems), findsNothing);
    expect(
      find.byKey(_refreshLoginItem),
      findsNothing,
      reason: 'unsupported 没有可刷新的系统状态，不提供无效入口',
    );

    // A greyed switch must not send a register request.
    await tester.tap(_switch(_launchAtLogin));
    await tester.pump();
    expect(login.setRequests, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error：开关灰显并带可操作的重试；重试后按系统状态恢复', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(
        status: LoginItemStatus.error,
        detail: '登录项操作失败（kSMErrorInvalidSignature）',
      ),
    );
    final c = await _pumpSettings(tester, loginItem: login);

    expect(_textOf(tester, _loginStatus), '登录项状态异常');
    expect(find.byKey(_loginDetail), findsOneWidget);
    expect(find.textContaining('kSMErrorInvalidSignature'), findsOneWidget);
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).onChanged, isNull);
    expect(find.byKey(_retryLoginItem), findsOneWidget);
    expect(
      tester.widget(find.byKey(_retryLoginItem)),
      isA<TextButton>(),
      reason: '重试是次级文本操作，不是主按钮',
    );
    expect(
      find.byKey(_refreshLoginItem),
      findsNothing,
      reason: 'error 态只保留「重试」，不再出现第二个等价的刷新入口',
    );

    // Retry is read-only: a recovered system status re-enables the switch.
    login.status = const LoginItemState(status: LoginItemStatus.enabled);
    await tester.tap(find.byKey(_retryLoginItem));
    await tester.pump();
    await _settle(
      tester,
      () => c.loginItemState?.status == LoginItemStatus.enabled,
      reason: '重试后重新读取登录项状态',
    );
    expect(find.byKey(_loginStatus), findsNothing, reason: '恢复为常规状态后不再显示状态行');
    final recovered = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(recovered.value, isTrue);
    expect(recovered.onChanged, isNotNull);
    expect(find.byKey(_retryLoginItem), findsNothing);
    expect(find.byKey(_loginDetail), findsNothing);
    expect(
      find.byKey(_refreshLoginItem),
      findsNothing,
      reason: '「刷新状态」入口已移除',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('登录项开关：点击调用 fake 通道，系统确认前不乐观置开', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.notRegistered),
    )..setGate = Completer<LoginItemState>();
    final c = await _pumpSettings(tester, loginItem: login);

    final swFinder = _switch(_launchAtLogin);
    expect(tester.widget<Switch>(swFinder).value, isFalse);
    await tester.tap(swFinder);
    await tester.pump();

    expect(login.setRequests, [true], reason: '点击必须调用 native 注册通道');
    expect(
      tester.widget<Switch>(swFinder).value,
      isFalse,
      reason: '系统确认前不得乐观显示为开',
    );
    expect(c.loginItemBusy, isTrue);
    expect(tester.widget<Switch>(swFinder).onChanged, isNull);
    expect(_textOf(tester, _loginStatus), '正在处理登录项状态…');
    expect(
      find.byKey(_refreshLoginItem),
      findsNothing,
      reason: '处理中不得再提供可点的刷新入口（避免并发读取互相覆盖）',
    );

    // The system finally reports enabled: only then may the switch show on.
    login.status = const LoginItemState(status: LoginItemStatus.enabled);
    login.setGate!.complete(login.status);
    await _settle(
      tester,
      () => c.loginItemState?.status == LoginItemStatus.enabled,
      reason: '系统确认登录项已开启',
    );
    await tester.pump();
    expect(tester.widget<Switch>(swFinder).value, isTrue);
    expect(c.loginItemBusy, isFalse);
    expect(login.readCalls, 2, reason: '注册后必须重新读取系统状态');
    expect(find.byType(SnackBar), findsNothing, reason: '成功不应弹提示');
    expect(tester.takeException(), isNull);
  });

  testWidgets('登录项设置失败：不显示成功，开关回到系统状态', (tester) async {
    final login =
        _FakeLoginItemService(
            const LoginItemState(status: LoginItemStatus.notRegistered),
          )
          ..statusAfterSet = const LoginItemState(
            status: LoginItemStatus.error,
            detail: '登录项操作失败（kSMErrorInvalidSignature）',
          );
    final c = await _pumpSettings(tester, loginItem: login);

    await tester.tap(_switch(_launchAtLogin));
    await tester.pump();
    await _settle(
      tester,
      () => find.byType(SnackBar).evaluate().isNotEmpty,
      reason: '登录项失败提示',
    );

    expect(login.setRequests, [true]);
    expect(c.loginItemState?.status, LoginItemStatus.error);
    final sw = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(sw.value, isFalse, reason: '失败后不得显示为已开启');
    expect(sw.onChanged, isNull);
    expect(_textOf(tester, _loginStatus), '登录项状态异常');
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.textContaining('kSMErrorInvalidSignature'),
      ),
      findsOneWidget,
      reason: '失败原因必须通过 SnackBar 告诉用户',
    );
    expect(find.text('已开启登录时自动启动'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('静默启动/关闭隐藏：保存成功后调用窗口通道并落盘', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.notRegistered),
    );
    final window = _FakeWindowPreferencesService();
    final c = await _pumpSettings(
      tester,
      loginItem: login,
      windowPreferences: window,
      // The local-engine cards lengthen the ASR group; keep the trailing
      // startup rows laid out for the whole flow.
      size: const Size(720, 5600),
    );

    try {
      await tester.tap(_switch(_silentStart));
      await tester.pump();
      expect(c.silentStart, isTrue, reason: '点击后先反映到内存');
      await _settle(
        tester,
        () => window.calls.isNotEmpty,
        reason: '静默启动保存成功后调用 window 通道',
      );
      expect(window.calls.single, {
        'silentStart': true,
        'hideOnClose': true,
        'initial': false,
      });
      expect(
        (await _readSettings(tester))['silentStart'],
        isTrue,
        reason: '静默启动必须落盘',
      );
      expect(find.byType(SnackBar), findsNothing, reason: '保存成功不弹提示');

      // The ASR group grew (service presets + test-upload action), so the
      // 启动与窗口 group can sit just below the 720×1600 viewport. Scroll the
      // target into view instead of assuming the old page height.
      await tester.ensureVisible(_switch(_hideOnClose));
      await tester.pump();
      await tester.tap(_switch(_hideOnClose));
      await tester.pump();
      expect(c.hideOnClose, isFalse, reason: '点击后先反映到内存');
      await _settle(
        tester,
        () => window.calls.length >= 2,
        reason: '关闭隐藏保存成功后调用 window 通道',
      );
      expect(window.calls.last, {
        'silentStart': true,
        'hideOnClose': false,
        'initial': false,
      });
      final saved = await _readSettings(tester);
      expect(saved['silentStart'], isTrue);
      expect(saved['hideOnClose'], isFalse);
      expect(
        tester.widget<Switch>(_switch(_launchAtLogin)).value,
        isFalse,
        reason: '登录项跟随系统状态（未开启）',
      );
      expect(find.byKey(_loginStatus), findsNothing, reason: '常规状态不显示状态行');
      expect(tester.takeException(), isNull);
    } finally {
      await _reanchorSettingsWrites(tester);
    }
  });

  testWidgets('保存失败：回滚开关并显示失败提示，不显示已保存', (tester) async {
    // A missing parent makes the strict save throw, exactly like a full disk
    // or a revoked container.
    AppSettingsStore.debugFileOverride = File(
      '${_root.root.path}/missing-dir/app_settings.json',
    );
    final window = _FakeWindowPreferencesService();
    final c = await _pumpSettings(
      tester,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      ),
      windowPreferences: window,
    );

    try {
      await tester.tap(_switch(_silentStart));
      await tester.pump();
      expect(c.silentStart, isTrue, reason: '保存前先反映到内存');
      await _settle(
        tester,
        () => find.byType(SnackBar).evaluate().isNotEmpty,
        reason: '保存失败提示',
      );

      expect(c.silentStart, isFalse, reason: '保存失败必须回滚内存值');
      expect(tester.widget<Switch>(_switch(_silentStart)).value, isFalse);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.textContaining('保存失败'),
        ),
        findsOneWidget,
      );
      expect(find.text('已保存'), findsNothing);
      expect(window.calls, isEmpty, reason: '保存失败不得把值推给窗口通道');

      // The same rollback contract applies to hide-on-close.
      await tester.tap(_switch(_hideOnClose));
      await tester.pump();
      expect(c.hideOnClose, isFalse, reason: '保存前先反映到内存');
      await _settle(tester, () => c.hideOnClose, reason: '关闭隐藏保存失败后回滚');
      expect(tester.widget<Switch>(_switch(_hideOnClose)).value, isTrue);
      expect(find.textContaining('保存失败'), findsOneWidget);
      expect(find.text('已保存'), findsNothing);
      expect(window.calls, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      await _reanchorSettingsWrites(tester);
    }
  });

  // ── 分组标题 / 页面框架 / 开关语义 / 桥接状态 ─────────────────────────

  testWidgets('四个分类导航、分组标题、长中文说明与默认开关值', (tester) async {
    final c = await _pumpSettings(
      tester,
      size: const Size(720, 6000),
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    await _settleSettingsControls(tester);

    expect(find.text('偏好设置'), findsOneWidget, reason: '页面标题只用「偏好设置」');
    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    final titleStyle = appBar.titleTextStyle!;
    expect(titleStyle.fontSize, AppType.pageTitle.fontSize);
    expect(titleStyle.fontWeight, AppType.pageTitle.fontWeight);
    expect(titleStyle.color, AppColors.textPrimary);
    expect(appBar.actions, isNull, reason: '设置页没有页头动作');

    // Four category navigation entries with stable keys.
    for (final category in SettingsCategory.values) {
      expect(
        find.byKey(ValueKey('settings-nav-${category.name}')),
        findsOneWidget,
        reason: '分类导航 key 必须存在：${category.name}',
      );
    }
    expect(find.text('音频与设备'), findsOneWidget);
    expect(find.text('语音'), findsOneWidget);
    expect(find.text('存储与诊断'), findsOneWidget);

    // SectionLabel：macOS System Settings 分组标题（13 pt semibold textPrimary）。
    final generalSection = find.descendant(
      of: find.byKey(const ValueKey('settings-content-general')),
      matching: find.text('通用'),
    );
    final sectionStyle = tester.widget<Text>(generalSection).style!;
    expect(sectionStyle.fontSize, 13);
    expect(sectionStyle.height, 18 / 13);
    expect(sectionStyle.fontWeight, FontWeight.w600);
    expect(sectionStyle.color, AppColors.textPrimary);

    // ── 通用：外观主题、语言、启动与窗口、提醒 ──────────────────────
    for (final label in const ['启动与窗口', '提醒']) {
      expect(find.text(label), findsOneWidget, reason: '分组标题必须可见：$label');
    }
    for (final key in const [
      'settings-general-group',
      'settings-startup-group',
      'settings-notifications-group',
    ]) {
      expect(
        find.byKey(ValueKey(key)),
        findsOneWidget,
        reason: '分组 key 必须存在：$key',
      );
    }
    expect(find.byKey(const ValueKey('settings-app-theme')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-app-locale')), findsOneWidget);
    expect(find.text('外观主题'), findsOneWidget);
    expect(
      tester.widget<Switch>(_switch(_launchAtLogin)).value,
      isTrue,
      reason: '登录项跟随系统状态',
    );
    expect(tester.widget<Switch>(_switch(_silentStart)).value, isFalse);
    expect(tester.widget<Switch>(_switch(_hideOnClose)).value, isTrue);
    expect(
      tester
          .widget<Switch>(_switch(const ValueKey('settings-notify-master')))
          .value,
      isTrue,
    );

    // ── 音频与设备：声场、自检、音频链路、传输 ────────────────────────
    await _goCategory(tester, SettingsCategory.audioDevice);
    await _settleSettingsControls(tester);
    for (final label in const ['录音声场', '音频链路', '传输']) {
      expect(find.text(label), findsOneWidget, reason: '分组标题必须可见：$label');
    }
    for (final key in const [
      'settings-audio-profile-group',
      'settings-audio-pipeline-group',
      'settings-transfer-group',
    ]) {
      expect(
        find.byKey(ValueKey(key)),
        findsOneWidget,
        reason: '分组 key 必须存在：$key',
      );
    }
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-audio-profile-group')),
        matching: find.byKey(const ValueKey('settings-self-test')),
      ),
      findsOneWidget,
      reason: '试音自检位于录音声场分组',
    );
    expect(
      tester.widget<Switch>(_switchInGroup('settings-transfer-group')).value,
      isTrue,
      reason: '自动传输默认开（controller.autoRealtime）',
    );
    final rowTitle = tester.widget<Text>(find.text('自动传输')).style!;
    expect(rowTitle.fontSize, 13);
    expect(rowTitle.fontWeight, FontWeight.w500);
    expect(rowTitle.height, closeTo(18 / 13, 0.001));
    expect(rowTitle.color, AppColors.textPrimary);
    final rowSubtitle = tester.widget<Text>(find.text('自动下载设备上的历史录音')).style!;
    expect(rowSubtitle.fontSize, 12);
    expect(rowSubtitle.height, 17 / 12);
    expect(rowSubtitle.fontWeight, FontWeight.w400);
    expect(rowSubtitle.color, AppColors.textSecondary);
    // 只读诊断行：音频链路的固定契约值。
    expect(find.text('48 kHz / PCM16 / 单声道'), findsOneWidget);
    expect(find.text('虚拟麦克风'), findsOneWidget);
    expect(find.text('目标设备'), findsOneWidget);

    // ── 语音：转写方式与热词 ────────────────────────────────────────
    await _goCategory(tester, SettingsCategory.speech);
    await _settle(
      tester,
      () =>
          find
              .byKey(const ValueKey('settings-asr-hub'))
              .evaluate()
              .isNotEmpty &&
          find.text('正在读取服务配置…').evaluate().isEmpty,
      reason: '语音转文字分组加载完成',
    );
    expect(find.text('语音转文字'), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-asr-group')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('settings-asr-off-note')),
      findsOneWidget,
      reason: '未选择转写方式时只显示关闭说明',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-auto-switch')),
      findsNothing,
      reason: '转写方式为关闭时不显示自动转写开关',
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-asr-group')),
        matching: find.byType(Switch),
      ),
      findsNothing,
      reason: '关闭模式没有开关行',
    );

    // ── 存储与诊断：录音存储与保留、音频桥接与诊断 ─────────────────────
    await _goCategory(tester, SettingsCategory.storageDiagnostics);
    await _settleSettingsControls(tester);
    for (final label in const ['录音存储与保留', '音频桥接与诊断']) {
      expect(find.text(label), findsOneWidget, reason: '分组标题必须可见：$label');
    }
    for (final key in const [
      'settings-storage-group',
      'settings-diagnostics-group',
    ]) {
      expect(
        find.byKey(ValueKey(key)),
        findsOneWidget,
        reason: '分组 key 必须存在：$key',
      );
    }
    // 长中文说明逐字可见（不截断、不改写）。
    const retention =
        '由本 App 开始并正常结束的录音，在 Mac 本地副本校验完整后会自动从设备删除；'
        '设备按键开始、暂停过或断连过的录音会保留，Mac 副本和文字稿不受影响。';
    expect(find.text(retention), findsOneWidget, reason: '放弃删除的完整边界条件必须一次说明');
    final retentionText = tester.widget<Text>(find.text(retention));
    expect(retentionText.maxLines, isNull, reason: '长中文说明必须完整换行，不得省略');
    expect(retentionText.overflow, isNull);
    expect(
      retentionText.style?.color,
      AppColors.textSecondary,
      reason: '正常说明用次要色，不用告警色',
    );
    expect(
      tester.widget<Switch>(_switch(_autoDelete)).value,
      isTrue,
      reason: '用完自动清理设备录音默认开',
    );
    expect(c.autoDeleteDeviceRecordings, isTrue);
    expect(
      tester.widget<Switch>(_switch(_autoWav)).value,
      isFalse,
      reason: '额外保存 WAV 副本默认关',
    );
    expect(c.autoGenerateWav, isFalse);
    expect(
      find.byKey(const ValueKey('settings-open-exports-directory')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-open-quarantine')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('分类布局：720 宽左侧 180 分类栏，1180 宽内容列最大 660 居中', (tester) async {
    await _pumpSettings(
      tester,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      ),
    );
    expect(tester.getTopLeft(find.text('偏好设置')).dx, closeTo(24, 0.01));
    final rail = find.byKey(const ValueKey('settings-category-rail'));
    expect(rail, findsOneWidget);
    expect(tester.getSize(rail).width, closeTo(180, 0.01));
    final group720 = tester.getRect(
      find.byKey(const ValueKey('settings-general-group')),
    );
    // 180 rail + 1 divider + 24 content padding = 205; right = 720 - 24 = 696.
    expect(group720.left, closeTo(205, 0.01));
    expect(group720.right, closeTo(696, 0.01));
    expect(group720.width, lessThanOrEqualTo(660));

    await _pumpSettings(
      tester,
      size: const Size(1180, 1400),
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      ),
    );
    expect(tester.getTopLeft(find.text('偏好设置')).dx, closeTo(24, 0.01));
    final railWide = find.byKey(const ValueKey('settings-category-rail'));
    expect(tester.getSize(railWide).width, closeTo(180, 0.01));
    final groupWide = tester.getRect(
      find.byKey(const ValueKey('settings-general-group')),
    );
    expect(groupWide.width, closeTo(660, 0.01), reason: '右列最大宽度 660');
    // Right pane: 1180 - 181 = 999; inner padding leaves 951; centred 660
    // starts at 181 + 24 + (951 - 660) / 2 = 350.5.
    expect(groupWide.left, closeTo(350.5, 0.01));
    expect(groupWide.right, closeTo(1010.5, 0.01));
  });

  testWidgets('开关行语义：标题/说明与开关状态合并为一个节点', (tester) async {
    final handle = tester.ensureSemantics();
    await _pumpSettings(
      tester,
      size: const Size(720, 6000),
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );

    const rowsByCategory = <SettingsCategory, Map<String, (String?, bool)>>{
      SettingsCategory.general: {
        '启用提醒': ('应用内提醒', true),
        '录音意外中断': (null, true),
        '设备电量低': (null, true),
        '桥接未就绪': (null, true),
        '后台转写完成': (null, true),
        '自动切回暂停': (null, true),
        '提示音': (null, true),
        '登录时自动启动': ('登录 macOS 后自动在菜单栏启动', true),
        '静默启动': ('启动后只显示菜单栏图标', false),
        '关闭窗口时隐藏到菜单栏': ('点关闭按钮时隐藏主窗口', true),
      },
      SettingsCategory.audioDevice: {
        '自动传输': ('自动下载设备上的历史录音', true),
        '防止蓝牙耳机抢走麦克风': ('soundcore Work', false),
      },
      SettingsCategory.storageDiagnostics: {
        '用完自动清理设备录音': ('由本 App 开始并正常结束', true),
        '额外保存 WAV 副本': ('开启后', false),
        '空闲时暂停音频监听': ('空闲时暂停后台', true),
      },
    };

    await _settleSettingsControls(tester);
    var first = true;
    for (final entry in rowsByCategory.entries) {
      if (!first) {
        await _goCategory(tester, entry.key);
        await _settleSettingsControls(tester);
      }
      first = false;
      for (final row in entry.value.entries) {
        // Looked up by semantics label (not by widget type) so any row that is
        // merged into one accessible node satisfies this contract. Anchor to
        // the first line so a title such as 「提示音」 does not also match
        // another row's subtitle that mentions it.
        final node = find.bySemanticsLabel(
          RegExp(
            '^${RegExp.escape(row.key)}'
            r'(?:\n|$)',
          ),
        );
        expect(node, findsOneWidget, reason: '开关行必须只有一个带标题的语义节点：${row.key}');
        final data = tester.getSemantics(node).getSemanticsData();
        expect(
          data.label,
          contains(row.key),
          reason: '合并语义节点必须带行标题：${row.key}',
        );
        final subtitle = row.value.$1;
        if (subtitle != null) {
          expect(
            data.label,
            contains(subtitle),
            reason: '合并语义节点必须带行说明：${row.key}',
          );
        } else {
          final lines = data.label.split('\n');
          expect(
            lines.length,
            greaterThanOrEqualTo(2),
            reason: '合并语义节点必须同时带标题与说明：${row.key}',
          );
          expect(lines[1].trim(), isNotEmpty, reason: '行说明不能为空：${row.key}');
        }
        expect(
          data.flagsCollection.isToggled,
          row.value.$2 ? Tristate.isTrue : Tristate.isFalse,
          reason: '读屏必须在同一节点读到标题、说明与开/关状态：${row.key}',
        );
      }
    }
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('十五个开关不覆盖配色：轨道/拇指跟随共享 switchTheme', (tester) async {
    await _pumpSettings(
      tester,
      size: const Size(720, 6000),
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    await _settleSettingsControls(tester);

    var checked = 0;
    void checkSwitches(List<Finder> finders) {
      for (final finder in finders) {
        final sw = tester.widget<Switch>(finder);
        expect(sw.activeThumbColor, isNull, reason: '不得本地覆盖选中拇指色');
        expect(
          sw.activeTrackColor,
          isNull,
          reason: '不得把选中轨道改成 accent 45%（thumb/轨道对比度 < 3:1）',
        );
        expect(sw.inactiveThumbColor, isNull);
        expect(sw.inactiveTrackColor, isNull);
        checked++;
      }
    }

    // 共享主题采用 Apple macOS 胶囊开关：白拇指、选中轨道 accent、关闭轨道 borderStrong、无描边。
    final theme = Theme.of(
      tester.element(find.byKey(const ValueKey('settings-general-group'))),
    );
    expect(
      theme.switchTheme.thumbColor!.resolve({WidgetState.selected}),
      const Color(0xFFFFFFFF),
    );
    expect(
      theme.switchTheme.thumbColor!.resolve(<WidgetState>{}),
      const Color(0xFFFFFFFF),
    );
    expect(
      theme.switchTheme.trackColor!.resolve({WidgetState.selected}),
      AppColors.accent,
    );
    expect(
      theme.switchTheme.trackColor!.resolve(<WidgetState>{}),
      AppColors.borderStrong,
    );
    expect(theme.switchTheme.trackOutlineWidth!.resolve(<WidgetState>{}), 0.0);

    checkSwitches([
      for (final key in const [
        'settings-notify-master',
        'settings-notify-recording-disconnected',
        'settings-notify-low-battery',
        'settings-notify-bridge-unhealthy',
        'settings-notify-transcription-done',
        'settings-notify-input-guard-paused',
        'settings-alert-sound',
      ])
        _switch(ValueKey(key)),
      _switch(_launchAtLogin),
      _switch(_silentStart),
      _switch(_hideOnClose),
    ]);

    await _goCategory(tester, SettingsCategory.audioDevice);
    await _settleSettingsControls(tester);
    checkSwitches([
      _switchInGroup('settings-transfer-group'),
      _switch(const ValueKey('settings-auto-restore-input')),
    ]);

    await _goCategory(tester, SettingsCategory.storageDiagnostics);
    await _settleSettingsControls(tester);
    checkSwitches([
      _switch(_autoDelete),
      _switch(_autoWav),
      _switch(const ValueKey('settings-monitor-idle-sleep')),
    ]);
    expect(checked, 15);
  });

  testWidgets('登录项：常规状态隐藏状态行，回到前台静默只读刷新，busy 时显示处理中', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.notRegistered),
    );
    final c = await _pumpSettings(tester, loginItem: login);
    _restoreLifecycleOnTeardown(tester);

    // The manual refresh button is gone and the status row is hidden while the
    // system status is a normal, toggleable one.
    expect(find.byKey(_refreshLoginItem), findsNothing, reason: '「刷新状态」按钮已移除');
    expect(find.byKey(_loginStatus), findsNothing, reason: '常规状态不显示状态行');
    final initial = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(initial.value, isFalse);
    expect(initial.onChanged, isNotNull, reason: '常规状态开关可用');
    expect(login.setRequests, isEmpty);

    // Coming back to the foreground re-reads the system status read-only.
    final readsBefore = login.readCalls;
    _resumeFromBackground(tester);
    await tester.pump();
    await _settle(
      tester,
      () => login.readCalls > readsBefore,
      reason: '回到前台重新读取登录项',
    );
    await tester.pump();
    expect(login.setRequests, isEmpty, reason: '回到前台刷新只读，不得注册/注销登录项');
    expect(find.byKey(_loginStatus), findsNothing, reason: '常规状态仍不显示状态行');
    expect(find.byKey(_refreshLoginItem), findsNothing);

    // 用户在系统设置里允许本 App 后返回：回到前台就能看到系统真值。
    login.status = const LoginItemState(status: LoginItemStatus.enabled);
    final readsBeforeAllowed = login.readCalls;
    _resumeFromBackground(tester);
    await tester.pump();
    await _settle(
      tester,
      () =>
          login.readCalls > readsBeforeAllowed &&
          c.loginItemState?.status == LoginItemStatus.enabled,
      reason: '回到前台后看到系统已允许',
    );
    await tester.pump();
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).value, isTrue);
    expect(login.setRequests, isEmpty, reason: '允许发生在系统设置里，刷新不得写入');
    expect(find.byKey(_loginStatus), findsNothing);

    // busy 时显示处理中且开关禁用：刷新与开关共用同一个系统读取，不能并发。
    login.status = const LoginItemState(status: LoginItemStatus.notRegistered);
    login.setGate = Completer<LoginItemState>();
    await tester.tap(_switch(_launchAtLogin));
    await tester.pump();
    expect(c.loginItemBusy, isTrue);
    expect(_textOf(tester, _loginStatus), '正在处理登录项状态…');
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).onChanged, isNull);
    expect(
      find.byKey(_refreshLoginItem),
      findsNothing,
      reason: '处理中不得提供可点的刷新入口',
    );
    login.setGate!.complete(login.status);
    await _settle(
      tester,
      () =>
          !c.loginItemBusy &&
          c.loginItemState?.status == LoginItemStatus.notRegistered,
      reason: '关闭后重新读取系统状态',
    );
    await tester.pump();
    expect(find.byKey(_loginStatus), findsNothing, reason: '处理结束后恢复隐藏状态行');
    expect(find.byKey(_refreshLoginItem), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('登录项：仅 resumed 触发一次静默刷新，在途刷新被锁存丢弃', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final c = await _pumpSettings(tester, loginItem: login);
    _restoreLifecycleOnTeardown(tester);
    expect(login.readCalls, 1, reason: '挂载后读取一次登录项状态');
    expect(c.loginItemState?.status, LoginItemStatus.enabled);

    // Other lifecycle states never re-read the login item.
    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.detached,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
      expect(login.readCalls, 1, reason: '$state 不得刷新登录项状态');
    }
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(login.readCalls, 1);

    // resumed starts one silent refresh: the switch keeps its value and stays
    // enabled, and no busy state or status row appears while it is in flight.
    final resumedRead = Completer<LoginItemState>();
    login.readGate = resumedRead;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(login.readCalls, 2, reason: 'resumed 只触发一次刷新');
    expect(c.loginItemBusy, isFalse, reason: 'resumed 的刷新是静默的');
    expect(find.byKey(_loginStatus), findsNothing, reason: '静默刷新不显示状态行');
    final sw = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(sw.value, isTrue, reason: '静默刷新期间开关保持原值');
    expect(sw.onChanged, isNotNull, reason: '静默刷新期间开关保持可用');

    // A second resumed while the first refresh is still in flight is dropped
    // by the login-item latch.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(login.readCalls, 2, reason: '在途刷新持有锁存，第二次 resumed 被丢弃');

    resumedRead.complete(const LoginItemState(status: LoginItemStatus.enabled));
    await _settle(
      tester,
      () =>
          !c.loginItemBusy &&
          c.loginItemState?.status == LoginItemStatus.enabled,
      reason: '静默刷新完成',
    );
    await tester.pump();
    expect(login.readCalls, 2, reason: '一次 resumed 只读取一次');
    expect(c.loginItemBusy, isFalse);
    expect(find.byKey(_loginStatus), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('登录项：分组销毁后 resumed 不再刷新状态', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final c = await _pumpSettings(tester, loginItem: login);
    _restoreLifecycleOnTeardown(tester);
    expect(login.readCalls, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(c.loginItemState?.status, LoginItemStatus.enabled);

    _resumeFromBackground(tester);
    await tester.pump();
    expect(login.readCalls, 1, reason: '已销毁的分组不再触发刷新');
    expect(tester.takeException(), isNull);
  });

  testWidgets('登录项：状态行只在首个读取、可见处理中与异常状态显示', (tester) async {
    // First load: the first frame shows the loading row, the next pump shows
    // the in-flight read, both before the read completes.
    final gatedRead = Completer<LoginItemState>();
    final gated = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    )..readGate = gatedRead;
    final gatedController = await _pumpSettings(
      tester,
      loginItem: gated,
      settleStartup: false,
    );
    expect(_textOf(tester, _loginStatus), '正在读取登录项状态…');
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).onChanged, isNull);
    await tester.pump();
    expect(_textOf(tester, _loginStatus), '正在处理登录项状态…');
    expect(gatedController.loginItemBusy, isTrue);
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).onChanged, isNull);
    gatedRead.complete(const LoginItemState(status: LoginItemStatus.enabled));
    await _settle(
      tester,
      () => gatedController.loginItemState?.status == LoginItemStatus.enabled,
      reason: '首个登录项读取完成',
    );
    await tester.pump();
    expect(find.byKey(_loginStatus), findsNothing, reason: 'enabled 不显示状态行');
    final enabledSwitch = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(enabledSwitch.value, isTrue);
    expect(enabledSwitch.onChanged, isNotNull);

    // notRegistered is the other normal, toggleable state: no status row.
    final notRegistered = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.notRegistered),
    );
    final c = await _pumpSettings(tester, loginItem: notRegistered);
    expect(
      find.byKey(_loginStatus),
      findsNothing,
      reason: 'notRegistered 不显示状态行',
    );
    final offSwitch = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(offSwitch.value, isFalse);
    expect(offSwitch.onChanged, isNotNull);

    // A visible operation in flight shows the busy row and disables the switch.
    notRegistered.setGate = Completer<LoginItemState>();
    await tester.tap(_switch(_launchAtLogin));
    await tester.pump();
    expect(_textOf(tester, _loginStatus), '正在处理登录项状态…');
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).onChanged, isNull);
    notRegistered.setGate!.complete(
      const LoginItemState(status: LoginItemStatus.notRegistered),
    );
    await _settle(tester, () => !c.loginItemBusy, reason: '可见处理结束');
    await tester.pump();
    expect(find.byKey(_loginStatus), findsNothing);

    // requiresApproval: status line, approval hint and the settings button.
    await _pumpSettings(
      tester,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.requiresApproval),
      ),
    );
    expect(_textOf(tester, _loginStatus), '已注册，等待系统允许');
    expect(find.byKey(_loginApproval), findsOneWidget);
    expect(find.byKey(_openLoginItems), findsOneWidget);

    // error: status line, detail and retry.
    await _pumpSettings(
      tester,
      loginItem: _FakeLoginItemService(
        const LoginItemState(
          status: LoginItemStatus.error,
          detail: '登录项操作失败（kSMErrorInvalidSignature）',
        ),
      ),
    );
    expect(_textOf(tester, _loginStatus), '登录项状态异常');
    expect(find.byKey(_loginDetail), findsOneWidget);
    expect(find.byKey(_retryLoginItem), findsOneWidget);

    // unsupported: status line and detail, no retry or settings button.
    await _pumpSettings(
      tester,
      loginItem: _FakeLoginItemService(
        const LoginItemState(
          status: LoginItemStatus.unsupported,
          detail: '请手动添加本 App。',
        ),
      ),
    );
    expect(_textOf(tester, _loginStatus), '当前环境不支持自动设置');
    expect(find.byKey(_loginDetail), findsOneWidget);
    expect(find.byKey(_retryLoginItem), findsNothing);
    expect(find.byKey(_openLoginItems), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('登录项：门控中的回前台刷新不显示状态行，完成后开关跟随系统状态', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final c = await _pumpSettings(tester, loginItem: login);
    _restoreLifecycleOnTeardown(tester);
    expect(tester.widget<Switch>(_switch(_launchAtLogin)).value, isTrue);

    final readsBefore = login.readCalls;
    final resumedRead = Completer<LoginItemState>();
    login.readGate = resumedRead;
    _resumeFromBackground(tester);
    await tester.pump();
    expect(login.readCalls, readsBefore + 1, reason: 'resumed 触发刷新');
    expect(find.byKey(_loginStatus), findsNothing, reason: '静默刷新不显示状态行');
    final during = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(during.value, isTrue, reason: '刷新期间开关保持旧值');
    expect(during.onChanged, isNotNull, reason: '刷新期间开关保持可用');
    expect(c.loginItemBusy, isFalse);

    resumedRead.complete(
      const LoginItemState(status: LoginItemStatus.notRegistered),
    );
    await _settle(
      tester,
      () => c.loginItemState?.status == LoginItemStatus.notRegistered,
      reason: '静默刷新完成',
    );
    await tester.pump();
    final after = tester.widget<Switch>(_switch(_launchAtLogin));
    expect(after.value, isFalse, reason: '开关跟随新的系统状态');
    expect(after.onChanged, isNotNull);
    expect(find.byKey(_loginStatus), findsNothing, reason: '常规状态仍不显示状态行');
    expect(login.setRequests, isEmpty, reason: '回前台刷新从不注册或注销');
    expect(tester.takeException(), isNull);
  });

  testWidgets('开关槽 40×24、右缘贴内容列，开关与标题首行同顶（十五个开关）', (tester) async {
    await _pumpSettings(
      tester,
      size: const Size(720, 4200),
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    await _settleSettingsControls(tester);

    const rowsByCategory = <SettingsCategory, List<(String, String)>>{
      SettingsCategory.general: [
        ('settings-notify-master', '启用提醒'),
        ('settings-notify-recording-disconnected', '录音意外中断'),
        ('settings-notify-low-battery', '设备电量低'),
        ('settings-notify-bridge-unhealthy', '桥接未就绪'),
        ('settings-notify-transcription-done', '后台转写完成'),
        ('settings-notify-input-guard-paused', '自动切回暂停'),
        ('settings-alert-sound', '提示音'),
        ('settings-launch-at-login', '登录时自动启动'),
        ('settings-silent-start', '静默启动'),
        ('settings-hide-on-close', '关闭窗口时隐藏到菜单栏'),
      ],
      SettingsCategory.audioDevice: [
        ('settings-transfer-group', '自动传输'),
        ('settings-auto-restore-input', '防止蓝牙耳机抢走麦克风'),
      ],
      SettingsCategory.storageDiagnostics: [
        ('settings-auto-delete', '用完自动清理设备录音'),
        ('settings-auto-wav', '额外保存 WAV 副本'),
        ('settings-monitor-idle-sleep', '空闲时暂停音频监听'),
      ],
    };

    // 720 wide → 180 rail + 1 divider + 24 padding .. 720 - 24 = 696.
    expect(
      tester
          .getTopRight(find.byKey(const ValueKey('settings-general-group')))
          .dx,
      closeTo(696, 0.01),
      reason: '内容列右缘基准',
    );

    var first = true;
    for (final entry in rowsByCategory.entries) {
      if (!first) {
        await _goCategory(tester, entry.key);
        await _settleSettingsControls(tester);
      }
      first = false;
      for (final (key, title) in entry.value) {
        final row = find.byKey(ValueKey(key));
        final slot = find.descendant(of: row, matching: find.byType(AppSwitch));
        expect(slot, findsOneWidget, reason: '开关行必须使用紧凑 AppSwitch：$title');
        expect(
          tester.getSize(slot),
          const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
          reason: '开关槽必须是 40×24：$title',
        );

        // `shrinkWrap` + zero padding keeps the explicit Material Switch at
        // its 52×40 layout box; only the 52×32 track is scaled (0.75 → 39×24).
        final materialSwitch = find.descendant(
          of: slot,
          matching: find.byType(Switch),
        );
        expect(
          tester.getSize(materialSwitch),
          const Size(52, 40),
          reason: 'Switch 布局盒保持 52×40：$title',
        );
        final painted = tester.getRect(materialSwitch);
        expect(
          painted.width,
          closeTo(39, 0.01),
          reason: 'FittedBox 0.75 后可见宽度 39：$title',
        );
        expect(
          painted.height,
          closeTo(30, 0.01),
          reason: '52×32 轨道缩放为 39×24，40pt 布局盒溢出后为 30：$title',
        );

        // Row end == grouped card inner right edge (16 pt inside SectionGroup).
        final expectedRight = key == 'settings-transfer-group'
            ? tester.getTopRight(row).dx - AppSpacing.lg
            : tester.getTopRight(row).dx;
        expect(
          tester.getTopRight(slot).dx,
          closeTo(expectedRight, 0.01),
          reason: '开关右缘必须贴分组卡片内右缘：$title',
        );
        expect(
          tester.getTopRight(materialSwitch).dx,
          closeTo(expectedRight, 0.01),
          reason: 'FittedBox centerRight：缩放后的轨道仍贴右缘：$title',
        );
        expect(
          tester.getTopLeft(slot).dy,
          closeTo(tester.getTopLeft(find.text(title)).dy, 0.01),
          reason: 'Row 顶部对齐：24pt 开关槽与标题首行同顶：$title',
        );
      }
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('分组节奏：标签→首行 20、组间 20、启动组分隔线 32', (tester) async {
    await _pumpSettings(
      tester,
      size: const Size(720, 5200),
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    await _settleSettingsControls(tester);

    void checkLabelPairs(
      String category,
      List<(String, String, double)> pairs, {
      bool asrFirst = false,
    }) {
      for (final (label, firstRow, expected) in pairs) {
        final labelFinder = find.descendant(
          of: find.byKey(ValueKey('settings-content-$category')),
          matching: find.text(label),
        );
        final firstTop = asrFirst && label == '语音转文字'
            ? tester
                  .getTopLeft(
                    find.byKey(const ValueKey('settings-asr-mode-choice')),
                  )
                  .dy
            : tester.getTopLeft(find.text(firstRow)).dy;
        final gap = firstTop - tester.getBottomLeft(labelFinder).dy;
        expect(
          gap,
          closeTo(expected, 0.01),
          reason: '「$label」标签到首行应为 ${expected}pt',
        );
        expect(
          gap,
          lessThanOrEqualTo(24),
          reason: 'section 标题到首行不得超过 24pt：$label',
        );
      }
    }

    void checkGroupPairs(String category, List<(String, String)> pairs) {
      for (final (groupKey, nextLabel) in pairs) {
        final gap =
            tester.getTopLeft(find.text(nextLabel)).dy -
            tester.getBottomLeft(find.byKey(ValueKey(groupKey))).dy;
        expect(
          gap,
          closeTo(20, 0.01),
          reason: '上一组底线到「$nextLabel」标签必须 20pt',
        );
        expect(
          gap,
          lessThanOrEqualTo(24),
          reason: '分隔线到下一节标题不得超过 24pt：$nextLabel',
        );
      }
    }

    // 通用：通用、启动与窗口、提醒。
    checkLabelPairs('general', [
      ('通用', '外观主题', 20),
      ('启动与窗口', '登录时自动启动', 20),
      ('提醒', '启用提醒', 20),
    ]);
    checkGroupPairs('general', [
      ('settings-general-group', '启动与窗口'),
      ('settings-startup-group', '提醒'),
    ]);

    // Startup group internal dividers: 32 pt total, line ≈ 15.5 pt from each
    // side; the next title and the previous subtitle both sit ~16 pt away.
    final startupDividers = find.descendant(
      of: find.byKey(_startupGroup),
      matching: find.byType(Divider),
    );
    expect(startupDividers, findsNWidgets(2), reason: '启动与窗口组内两条分隔线');
    for (var i = 0; i < 2; i++) {
      expect(
        tester.getSize(startupDividers.at(i)).height,
        AppSpacing.xxl,
        reason: '启动组分隔线总高 32（线上/线下各约 15.5）',
      );
    }
    final firstLine = tester.getRect(startupDividers.at(0)).center.dy;
    expect(
      tester.getTopLeft(_inStartup('静默启动')).dy - firstLine,
      closeTo(AppSpacing.lg, 0.5),
      reason: '第一条分隔线到「静默启动」标题约 16pt',
    );
    final secondLine = tester.getRect(startupDividers.at(1)).center.dy;
    final silentSubtitle = _inStartup('启动后只显示菜单栏图标，不自动打开主窗口。仍可从菜单栏打开工作台。');
    expect(
      secondLine - tester.getBottomLeft(silentSubtitle).dy,
      closeTo(AppSpacing.lg, 0.5),
      reason: '说明文字底到第二条分隔线约 16pt',
    );
    expect(
      tester.getTopLeft(_inStartup('关闭窗口时隐藏到菜单栏')).dy - secondLine,
      closeTo(AppSpacing.lg, 0.5),
      reason: '第二条分隔线到「关闭窗口时隐藏到菜单栏」约 16pt',
    );

    // 音频与设备：录音声场、音频链路、传输。
    await _goCategory(tester, SettingsCategory.audioDevice);
    await _settleSettingsControls(tester);
    checkLabelPairs('audioDevice', [('音频链路', '虚拟麦克风', 20), ('传输', '自动传输', 20)]);
    checkGroupPairs('audioDevice', [
      ('settings-audio-profile-group', '音频链路'),
      ('settings-audio-pipeline-group', '传输'),
    ]);

    // 语音：语音转文字。
    await _goCategory(tester, SettingsCategory.speech);
    await _settle(
      tester,
      () =>
          find
              .byKey(const ValueKey('settings-asr-hub'))
              .evaluate()
              .isNotEmpty &&
          find.text('正在读取服务配置…').evaluate().isEmpty,
      reason: '语音转文字分组加载完成',
    );
    checkLabelPairs('speech', [
      // AdaptiveSegmented adds a 2 pt recessed track pad around SegmentedButton.
      ('语音转文字', '语音转文字已关闭；可随时开启，或继续仅把录音豆当作虚拟麦克风使用。', 20 + AppSpacing.xxs),
    ], asrFirst: true);

    // 存储与诊断：录音存储与保留、音频桥接与诊断。
    await _goCategory(tester, SettingsCategory.storageDiagnostics);
    await _settleSettingsControls(tester);
    checkLabelPairs('storageDiagnostics', [
      ('录音存储与保留', '用完自动清理设备录音', 20),
      ('音频桥接与诊断', '空闲时暂停音频监听', 20),
    ]);
    checkGroupPairs('storageDiagnostics', [
      ('settings-storage-group', '音频桥接与诊断'),
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('桥接日志：操作与标题同排、32pt、右缘贴内容列', (tester) async {
    await _pumpSettings(
      tester,
      category: SettingsCategory.storageDiagnostics,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    await _settleSettingsControls(tester);

    final diagnostics = find.byKey(
      const ValueKey('settings-diagnostics-group'),
    );
    await tester.ensureVisible(diagnostics);
    await tester.pump();

    final copy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    final open = find.byKey(const ValueKey('settings-bridge-log-open'));
    final title = find.text('桥接日志');
    // The subtitle depends on whether the helper log exists yet.
    final subtitle = find.descendant(
      of: diagnostics,
      matching: find.textContaining(RegExp('音频桥接重启|还没有日志')),
    );
    expect(subtitle, findsOneWidget);
    final groupInnerRight =
        tester.getTopRight(diagnostics).dx - AppSpacing.lg;

    for (final action in [copy, open]) {
      expect(
        tester.getSize(action).height,
        closeTo(AppLayout.controlMd, 0.01),
        reason: '桥接日志操作是 32pt 次级文本按钮',
      );
      expect(
        tester.getTopRight(action).dx,
        lessThanOrEqualTo(groupInnerRight + 0.01),
        reason: '操作不得越过分组卡片内右缘',
      );
    }
    expect(
      tester.getTopRight(open).dx,
      closeTo(groupInnerRight, 0.01),
      reason: '最右「打开」按钮右缘贴分组卡片内右缘',
    );
    expect(
      tester.getTopLeft(open).dy,
      closeTo(tester.getTopLeft(title).dy, 0.5),
      reason: '默认字号下两个操作与标题同排，不再浮在说明下方',
    );
    expect(
      tester.getBottomLeft(open).dy,
      lessThan(tester.getBottomLeft(subtitle).dy),
      reason: '按钮底不越过说明行底（与标题块同高，不是第三行）',
    );
    expect(
      tester.getTopRight(copy).dx,
      closeTo(tester.getTopLeft(open).dx - AppSpacing.xs, 0.5),
      reason: '两个操作同排、间距 4pt',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('桥接日志：复制最近 50 行前先脱敏主目录路径与凭证/密钥', (tester) async {
    final logDir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('bridge_log_redact_'),
    );
    addTearDown(() async {
      try {
        await logDir!.delete(recursive: true);
      } catch (_) {}
    });
    final logFile = File('${logDir!.path}/soundcore-bridge.log');
    final fakeHome = <String>['', 'Users', 'alice'].join('/');
    await tester.runAsync(
      () => logFile.writeAsString(
        'ready path=$fakeHome/Documents/test.opus\n'
        'url=https://bob:topsecret@api.example.com/v1?api_key=sk-1234567890abcdef\n'
        'Authorization: Bearer sk-live-secret-token-9999\n'
        '{"api_key": "json-secret-value"}\n',
      ),
    );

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

    await _pumpSettings(
      tester,
      category: SettingsCategory.storageDiagnostics,
      bridgeLogFile: logFile,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    await _settleSettingsControls(tester);

    final copy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pump();
    await _settle(
      tester,
      () => copied.isNotEmpty,
      reason: '复制脱敏后的桥接日志',
    );

    final clipboardText = copied.single;
    expect(clipboardText, isNot(contains(fakeHome)));
    expect(clipboardText, isNot(contains('bob:topsecret')));
    expect(clipboardText, isNot(contains('sk-1234567890abcdef')));
    expect(clipboardText, isNot(contains('sk-live-secret-token-9999')));
    expect(clipboardText, isNot(contains('json-secret-value')));
    expect(clipboardText, contains('ready path='));
    expect(tester.takeException(), isNull);
  });

  testWidgets('桥接状态：未通轴不显示裸正常，全绿才显示「正常」', (tester) async {
    final c = await _pumpSettings(
      tester,
      category: SettingsCategory.audioDevice,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      ),
    );
    final row = find.byKey(const ValueKey('settings-bridge-status'));
    expect(
      find.descendant(of: row, matching: find.text('启动中')),
      findsOneWidget,
      reason: '未收到 helper 健康前不得声称正常',
    );

    BridgeHealth fold(List<String> lines) {
      var health = const BridgeHealth.starting();
      for (final line in lines) {
        health = nextBridgeHealth(health, line);
      }
      return health;
    }

    // Engine is up but the helper has not connected to the App's PCM port and
    // the readback tap is unconfirmed: the old model called this 「正常」.
    c.updateBridgeHealth(
      fold([
        '[Bridge] audio profile=shirt',
        'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
      ]),
    );
    await tester.pump();
    expect(
      find.descendant(of: row, matching: find.text('未就绪')),
      findsOneWidget,
    );
    expect(find.descendant(of: row, matching: find.text('正常')), findsNothing);
    expect(
      find.descendant(of: row, matching: find.text('正常（受限）')),
      findsNothing,
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-bridge-axes')))
          .data,
      '引擎：正常 · 链路：未确认 · 回读：未确认',
    );
    final reason = find.byKey(const ValueKey('settings-bridge-reason'));
    expect(tester.widget<Text>(reason).data, '音频通道尚未接通');
    expect(
      tester.widget<Text>(reason).style?.color,
      AppColors.warning,
      reason: '未就绪原因用 warning 色，而不是一行普通次要说明',
    );
    expect(tester.widget<Text>(reason).maxLines, isNull);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-bridge-next-step')))
          .data,
      '确认 17890 端口空闲后重试',
    );

    // Engine and TCP are up, only readback is degraded: 「正常（受限）」.
    c.updateBridgeHealth(
      fold([
        '[Bridge] audio profile=shirt',
        'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
        '[Bridge] connected to 127.0.0.1:17890',
        '[Bridge] monitor start failed: boom',
      ]),
    );
    await tester.pump();
    expect(
      find.descendant(of: row, matching: find.text('正常（受限）')),
      findsOneWidget,
      reason: '回读 watchdog 未运行时不得显示无限定的「正常」',
    );
    expect(tester.widget<Text>(reason).data, '回读检测未就绪，请检查麦克风权限');
    expect(tester.widget<Text>(reason).style?.color, AppColors.warning);
    expect(find.descendant(of: row, matching: find.text('正常')), findsNothing);

    // All three axes up: the only state that may read as a bare 「正常」.
    c.updateBridgeHealth(
      fold([
        '[Bridge] audio profile=shirt',
        'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
        '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch',
        '[Bridge] connected to 127.0.0.1:17890',
      ]),
    );
    await tester.pump();
    expect(find.descendant(of: row, matching: find.text('正常')), findsOneWidget);
    expect(find.text('回读正常'), findsNothing, reason: '健康态不展开 detail');
    expect(find.byKey(const ValueKey('settings-bridge-reason')), findsNothing);
    expect(
      find.byKey(const ValueKey('settings-bridge-next-step')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('settings-bridge-axes')), findsNothing);

    c.updateBridgeHealth(
      const BridgeHealth.failed(detail: '未找到虚拟声卡 soundcore Work，请检查驱动'),
    );
    await tester.pump();
    expect(find.descendant(of: row, matching: find.text('异常')), findsOneWidget);
    final failure = find.text('未找到虚拟声卡 soundcore Work，请检查驱动');
    expect(failure, findsOneWidget);
    expect(tester.widget<Text>(failure).style?.color, AppThemeColors.light.dangerText);
    expect(
      tester.widget<Text>(failure).maxLines,
      isNull,
      reason: '长失败原因必须完整换行，不能省略',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('520×3600 @2.0×：桥接未就绪原因与下一步完整渲染、无溢出', (tester) async {
    final c = await _pumpSettings(
      tester,
      category: SettingsCategory.audioDevice,
      size: const Size(520, 3600),
      textScale: 2,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    var health = const BridgeHealth.starting();
    for (final line in [
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
      '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch',
    ]) {
      health = nextBridgeHealth(health, line);
    }
    c.updateBridgeHealth(health);
    await tester.pump();

    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-bridge-reason')))
          .data,
      '音频通道尚未接通',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-bridge-next-step')))
          .data,
      '确认 17890 端口空闲后重试',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('520×3600 @2.0×（720 最小窗扣侧栏）：四个分类长中文说明无溢出', (tester) async {
    await _pumpSettings(
      tester,
      size: const Size(520, 3600),
      textScale: 2,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    expect(tester.takeException(), isNull);
    // 窄于 720 时切换为顶部分类条，没有居中偏移，标题与正文列 24pt 对齐。
    expect(
      tester.getTopLeft(find.text('偏好设置')).dx,
      closeTo(24, 0.01),
      reason: '窄窗标题仍与正文列同一条左缘',
    );
    expect(find.byKey(const ValueKey('settings-category-bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-category-rail')), findsNothing);
    final generalRect = tester.getRect(
      find.byKey(const ValueKey('settings-general-group')),
    );
    expect(generalRect.left, closeTo(24, 0.01));
    expect(generalRect.right, closeTo(496, 0.01));

    // 滚到底：长中文（启动与窗口说明）也必须完整渲染且不溢出。
    await _scrollContentTo(tester, 'general', find.byKey(_startupGroup));
    await _settle(
      tester,
      () => tester.widget<Switch>(_switch(_launchAtLogin)).value,
      reason: '启动与窗口分组构建后读取登录项状态',
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(_startupGroup), findsOneWidget);
    expect(
      _inStartup('点关闭按钮时隐藏主窗口，App 和菜单栏图标继续运行。'),
      findsOneWidget,
      reason: '2.0× 下开关说明必须完整换行，不得省略',
    );

    // 2.0× 下开关槽与右缘仍是同一几何：卡片占满内容列（520 - 24 = 496），
    // 卡片内控件对齐到内右缘（496 - 16 = 480）。
    final startupRight = tester.getTopRight(find.byKey(_startupGroup)).dx;
    expect(startupRight, closeTo(496, 0.01));
    final startupInnerRight = startupRight - AppSpacing.lg;
    for (final (key, title) in const [
      ('settings-launch-at-login', '登录时自动启动'),
      ('settings-silent-start', '静默启动'),
      ('settings-hide-on-close', '关闭窗口时隐藏到菜单栏'),
    ]) {
      final slot = find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(AppSwitch),
      );
      expect(
        tester.getSize(slot),
        const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
        reason: '2.0× 下开关槽仍是 40×24：$title',
      );
      expect(
        tester.getTopRight(slot).dx,
        closeTo(startupInnerRight, 0.01),
        reason: '2.0× 下开关右缘仍贴分组卡片内右缘：$title',
      );
      expect(
        tester.getTopLeft(slot).dy,
        closeTo(tester.getTopLeft(find.text(title)).dy, 0.01),
        reason: '2.0× 下开关仍与标题首行同顶：$title',
      );
    }
    expect(
      find.byKey(_refreshLoginItem),
      findsNothing,
      reason: '2.0× 下不再有「刷新状态」按钮',
    );
    final startupLabelGap =
        tester.getTopLeft(_inStartup('登录时自动启动')).dy -
        tester.getBottomLeft(find.text('启动与窗口')).dy;
    expect(
      startupLabelGap,
      closeTo(20, 1),
      reason: '2.0× 下 section 标题到首行仍为 20pt（文本行盒取整允许 1pt）',
    );
    expect(startupLabelGap, lessThanOrEqualTo(24));
    final startupDividers = find.descendant(
      of: find.byKey(_startupGroup),
      matching: find.byType(Divider),
    );
    for (var i = 0; i < 2; i++) {
      expect(
        tester.getSize(startupDividers.at(i)).height,
        AppSpacing.xxl,
        reason: '2.0× 下启动组分隔线仍是 32pt 总高',
      );
    }

    // 音频与设备分类在 2.0× 窄宽下无溢出。
    await _goCategory(tester, SettingsCategory.audioDevice);
    await _settleSettingsControls(tester);
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('settings-audio-profile-group')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-transfer-group')),
      findsOneWidget,
    );

    // 语音分类在 2.0× 窄宽下无溢出。
    await _goCategory(tester, SettingsCategory.speech);
    await _settle(
      tester,
      () =>
          find
              .byKey(const ValueKey('settings-asr-hub'))
              .evaluate()
              .isNotEmpty &&
          find.text('正在读取服务配置…').evaluate().isEmpty,
      reason: '语音转文字分组加载完成',
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('settings-asr-group')), findsOneWidget);

    // 存储与诊断分类的长中文说明完整换行、无溢出。
    await _goCategory(tester, SettingsCategory.storageDiagnostics);
    await _settleSettingsControls(tester);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('由本 App 开始并正常结束').evaluate().isNotEmpty, isTrue);
    expect(
      find.byKey(const ValueKey('settings-storage-group')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-diagnostics-group')),
      findsOneWidget,
    );
  });

  testWidgets('520×3600 @2.0×：桥接日志操作回退为右对齐独立行', (tester) async {
    await _pumpSettings(
      tester,
      category: SettingsCategory.storageDiagnostics,
      size: const Size(520, 3600),
      textScale: 2,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );
    await _settleSettingsControls(tester);

    final diagnostics = find.byKey(
      const ValueKey('settings-diagnostics-group'),
    );
    await _scrollContentTo(tester, 'storageDiagnostics', diagnostics);
    expect(tester.takeException(), isNull);

    final copy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    final open = find.byKey(const ValueKey('settings-bridge-log-open'));
    final subtitle = find.descendant(
      of: diagnostics,
      matching: find.textContaining(RegExp('音频桥接重启|还没有日志')),
    );
    expect(subtitle, findsOneWidget);
    final groupInnerRight =
        tester.getTopRight(diagnostics).dx - AppSpacing.lg;

    // 大字号走堆叠分支：标题、说明、然后右对齐一行操作，不再与标题抢宽度。
    expect(
      tester.getTopLeft(open).dy,
      greaterThan(tester.getBottomLeft(subtitle).dy),
      reason: '2.0× 下两个操作独占说明下方一行',
    );
    expect(
      tester.getTopLeft(copy).dy,
      closeTo(tester.getTopLeft(open).dy, 0.5),
      reason: '两个操作仍同一行',
    );
    expect(
      tester.getTopRight(open).dx,
      closeTo(groupInnerRight, 0.01),
      reason: '2.0× 下操作行仍右对齐分组卡片内右缘',
    );
  });

  testWidgets('存储格式开关默认关且说明写清 WAV 额外体积', (tester) async {
    final c = await _pumpSettings(
      tester,
      category: SettingsCategory.storageDiagnostics,
      loginItem: _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      ),
    );

    final sw = tester.widget<Switch>(_switch(_autoWav));
    expect(sw.value, isFalse, reason: '默认只保留 .opus，不额外生成 WAV');
    expect(sw.onChanged, isNotNull, reason: '设置已加载，开关必须可点击');
    expect(
      find.descendant(
        of: find.byKey(_autoWav),
        matching: find.textContaining('.opus'),
      ),
      findsNothing,
      reason: '说明不再出现实现术语 .opus',
    );
    expect(
      find.descendant(
        of: find.byKey(_autoWav),
        matching: find.textContaining('默认关闭'),
      ),
      findsNothing,
      reason: '默认关闭由开关状态表达，说明不再写填充词',
    );
    expect(
      find.descendant(
        of: find.byKey(_autoWav),
        matching: find.textContaining('48 kHz WAV'),
      ),
      findsOneWidget,
      reason: '说明写清额外保存 48 kHz WAV',
    );
    expect(
      find.descendant(
        of: find.byKey(_autoWav),
        matching: find.textContaining('占用更多存储空间'),
      ),
      findsOneWidget,
      reason: '说明写清额外占用存储空间',
    );

    // 点击必须写回 controller（落盘链在 finally 里交还 root zone）。
    try {
      sw.onChanged!(true);
      await tester.pump();
      expect(c.autoGenerateWav, isTrue);
      sw.onChanged!(false);
      await tester.pump();
      expect(c.autoGenerateWav, isFalse);
      expect(tester.takeException(), isNull);
    } finally {
      await _reanchorSettingsWrites(tester);
    }
  });

  testWidgets('高视口下各分类 Tab 顺序与控件视觉顺序一致，Space 只切换一次并落盘', (tester) async {
    final handle = tester.ensureSemantics();
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final window = _FakeWindowPreferencesService();
    final c = _CountingSettingsController(
      loginItemService: login,
      windowPreferencesService: window,
    );
    final bridgeLog = (await tester.runAsync(() async {
      final file = File('${_root.root.path}/settings-keyboard-bridge.log');
      await file.writeAsString('[Bridge] ready: test fixture\n');
      return file;
    }))!;
    await _pumpSettings(
      tester,
      loginItem: login,
      windowPreferences: window,
      controller: c,
      bridgeLogFile: bridgeLog,
      size: const Size(720, 6000),
    );

    Future<void> waitLoaded(SettingsCategory category) async {
      await _settleSettingsControls(tester);
      if (category == SettingsCategory.general) {
        await _settle(
          tester,
          () =>
              c.settingsReady &&
              c.loginItemState != null &&
              find
                  .byKey(const ValueKey('settings-notify-master'))
                  .evaluate()
                  .isNotEmpty,
          reason: '通用分类加载完成',
        );
      } else if (category == SettingsCategory.speech) {
        await _settle(
          tester,
          () =>
              find
                  .byKey(const ValueKey('settings-asr-hub'))
                  .evaluate()
                  .isNotEmpty &&
              find.text('正在读取服务配置…').evaluate().isEmpty,
          reason: '语音分类加载完成',
        );
      } else if (category == SettingsCategory.storageDiagnostics) {
        await _settle(
          tester,
          () =>
              find
                  .byKey(const ValueKey('settings-monitor-idle-sleep'))
                  .evaluate()
                  .isNotEmpty &&
              find
                  .byKey(const ValueKey('settings-bridge-log-copy'))
                  .evaluate()
                  .isNotEmpty,
          reason: '存储与诊断分类加载完成',
        );
      }
      await tester.pump();
    }

    int compareRects(Rect a, Rect b) {
      final sameRow = a.top < b.bottom && b.top < a.bottom;
      if (sameRow) return a.left.compareTo(b.left);
      return a.top.compareTo(b.top);
    }

    Future<void> verifyTraversal(
      SettingsCategory category, {
      required Map<String, int> expectedCounts,
      required bool expectDisabled,
    }) async {
      final interactive = find.byWidgetPredicate(_isInteractiveControl);
      final interactiveCount = interactive.evaluate().length;
      final enabledUnits = <({String baseLabel, Element element, Rect rect})>[];
      final disabledElements = Map<Element, String>.identity();
      for (var i = 0; i < interactiveCount; i++) {
        final finder = interactive.at(i);
        final element = finder.evaluate().single;
        final widget = element.widget;
        final baseLabel = _controlLabel(element, 'control-$i');
        if (!_isEnabledInteractiveControl(widget)) {
          disabledElements[element] = baseLabel;
          continue;
        }
        enabledUnits.add((
          baseLabel: baseLabel,
          element: element,
          rect: tester.getRect(finder),
        ));
      }

      final grouped =
          <String, List<({String baseLabel, Element element, Rect rect})>>{};
      for (final unit in enabledUnits) {
        grouped.putIfAbsent(unit.baseLabel, () => []).add(unit);
      }
      final targets = <({String label, Element element, Rect rect})>[];
      for (final entry in grouped.entries) {
        final units = [...entry.value];
        if (units.length == 1) {
          targets.add((
            label: entry.key,
            element: units.single.element,
            rect: units.single.rect,
          ));
        } else {
          units.sort((a, b) => compareRects(a.rect, b.rect));
          for (var i = 0; i < units.length; i++) {
            targets.add((
              label: '${entry.key}#$i',
              element: units[i].element,
              rect: units[i].rect,
            ));
          }
        }
      }

      int countBase(String base) => targets
          .where(
            (target) =>
                target.label == base || target.label.startsWith('$base#'),
          )
          .length;

      for (final entry in expectedCounts.entries) {
        expect(
          countBase(entry.key),
          entry.value,
          reason: '${category.name} 可用控件计数：${entry.key}',
        );
      }
      if (expectDisabled) {
        expect(
          disabledElements,
          isNotEmpty,
          reason: '${category.name} 存在禁用控件，且不得纳入可用目标',
        );
      }

      // Reading order: the category navigation precedes the content column.
      final navTargets =
          targets.where((t) => t.label.startsWith('settings-nav-')).toList()
            ..sort((a, b) => compareRects(a.rect, b.rect));
      final contentTargets =
          targets.where((t) => !t.label.startsWith('settings-nav-')).toList()
            ..sort((a, b) => compareRects(a.rect, b.rect));
      final expectedOrder = [
        ...navTargets,
        ...contentTargets,
      ].map((t) => t.label).toList();

      final targetElements = Map<Element, String>.identity();
      for (final target in targets) {
        targetElements[target.element] = target.label;
      }
      String? focusedTargetLabel() {
        final context = FocusManager.instance.primaryFocus?.context;
        if (context == null) return null;
        var label = targetElements[context];
        if (label != null) return label;
        context.visitAncestorElements((ancestor) {
          label = targetElements[ancestor];
          return label == null;
        });
        return label;
      }

      bool focusInsideDisabled() {
        final context = FocusManager.instance.primaryFocus?.context;
        if (context == null) return false;
        if (disabledElements.containsKey(context)) return true;
        var found = false;
        context.visitAncestorElements((ancestor) {
          if (disabledElements.containsKey(ancestor)) {
            found = true;
            return false;
          }
          return true;
        });
        return found;
      }

      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      final visited = <String>[];
      var completedTargetsStep = -1;
      for (var step = 0; step < 420; step++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(
          focusInsideDisabled(),
          isFalse,
          reason: '禁用控件不得进入 Tab 焦点顺序（${category.name}, step $step）',
        );
        final label = focusedTargetLabel();
        expect(
          label,
          isNotNull,
          reason:
              'Tab 焦点必须落在已登记的可用控件上，不能静默忽略未登记控件'
              '（${category.name}, step $step, focus ${FocusManager.instance.primaryFocus}）',
        );
        if (!visited.contains(label)) {
          visited.add(label!);
        }
        if (completedTargetsStep < 0 && visited.length == targets.length) {
          completedTargetsStep = step;
        }
        if (completedTargetsStep >= 0 && step >= completedTargetsStep + 2) {
          break;
        }
      }
      expect(
        visited.length,
        targets.length,
        reason: '${category.name} 每个可用控件必须至少获得一次焦点',
      );
      expect(
        visited,
        expectedOrder,
        reason:
            '${category.name} Tab 焦点顺序必须与页面控件的阅读顺序一致，'
            '且每个可用开关/分段/按钮/输入框都可达',
      );
    }

    // ── 通用 ────────────────────────────────────────────────────────
    await waitLoaded(SettingsCategory.general);
    expect(
      find.byKey(_refreshLoginItem),
      findsNothing,
      reason: '通用分类不再有「刷新状态」按钮',
    );
    final notifyMaster = _switch(const ValueKey('settings-notify-master'));
    expect(tester.widget<Switch>(notifyMaster).onChanged, isNotNull);
    tester.widget<Switch>(notifyMaster).onChanged!(false);
    await tester.pump();
    await _settle(
      tester,
      () =>
          tester
                  .widget<Switch>(
                    _switch(
                      const ValueKey('settings-notify-recording-disconnected'),
                    ),
                  )
                  .onChanged ==
              null &&
          tester.widget<Switch>(notifyMaster).onChanged != null,
      reason: '关闭提醒总开关后子开关禁用',
    );
    await verifyTraversal(
      SettingsCategory.general,
      expectedCounts: const {
        'settings-nav-general': 1,
        'settings-nav-audioDevice': 1,
        'settings-nav-speech': 1,
        'settings-nav-storageDiagnostics': 1,
        'settings-app-theme': 3,
        'settings-app-locale': 1,
        'settings-launch-at-login': 1,
        'settings-silent-start': 1,
        'settings-hide-on-close': 1,
        'settings-notify-master': 1,
      },
      expectDisabled: true,
    );

    // ── 音频与设备 ──────────────────────────────────────────────────
    await _goCategory(tester, SettingsCategory.audioDevice);
    await waitLoaded(SettingsCategory.audioDevice);
    await verifyTraversal(
      SettingsCategory.audioDevice,
      expectedCounts: {
        'settings-nav-general': 1,
        'settings-nav-audioDevice': 1,
        'settings-nav-speech': 1,
        'settings-nav-storageDiagnostics': 1,
        'settings-audio-profile-group': AudioProfile.values.length,
        'settings-fix-default-input': 1,
        'settings-auto-restore-input': 1,
        'settings-self-test': 1,
        'settings-transfer-group': 1,
      },
      expectDisabled: false,
    );

    // ── 语音 ────────────────────────────────────────────────────────
    await _goCategory(tester, SettingsCategory.speech);
    await waitLoaded(SettingsCategory.speech);
    await verifyTraversal(
      SettingsCategory.speech,
      expectedCounts: const {
        'settings-nav-general': 1,
        'settings-nav-audioDevice': 1,
        'settings-nav-speech': 1,
        'settings-nav-storageDiagnostics': 1,
        'settings-asr-mode-choice': 3,
        'settings-asr-protocol': 0,
        'settings-asr-mode': 0,
        'settings-asr-preset-openai': 0,
      },
      expectDisabled: false,
    );

    // ── 存储与诊断 ──────────────────────────────────────────────────
    await _goCategory(tester, SettingsCategory.storageDiagnostics);
    await waitLoaded(SettingsCategory.storageDiagnostics);
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('settings-bridge-log-copy')),
          )
          .onPressed,
      isNotNull,
      reason: '隔离日志文件存在时桥接日志操作必须启用，以便纳入键盘覆盖',
    );
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('settings-bridge-log-open')),
          )
          .onPressed,
      isNotNull,
    );
    await verifyTraversal(
      SettingsCategory.storageDiagnostics,
      expectedCounts: const {
        'settings-nav-general': 1,
        'settings-nav-audioDevice': 1,
        'settings-nav-speech': 1,
        'settings-nav-storageDiagnostics': 1,
        'settings-auto-delete': 1,
        'settings-auto-wav': 1,
        'settings-monitor-idle-sleep': 1,
        'settings-bridge-log-copy': 1,
        'settings-bridge-log-open': 1,
        'settings-open-exports-directory': 1,
        'settings-open-quarantine': 1,
        'settings-export-diagnostics': 1,
        'settings-device-recheck': 1,
      },
      expectDisabled: false,
    );

    final autoDeleteSwitch = _switch(_autoDelete);
    final autoDeleteFinder = find.bySemanticsLabel(
      RegExp(
        '^用完自动清理设备录音'
        r'(?:\n|$)',
      ),
    );
    expect(
      tester
          .getSemantics(autoDeleteFinder)
          .getSemanticsData()
          .flagsCollection
          .isToggled,
      Tristate.isTrue,
    );

    try {
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await _tabTo(tester, autoDeleteSwitch, max: 200);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(c.autoDeleteCalls, 1, reason: 'Space 只能触发一次切换');
      expect(c.autoDeleteDeviceRecordings, isFalse);
      expect(tester.widget<Switch>(autoDeleteSwitch).value, isFalse);
      expect(
        tester
            .getSemantics(autoDeleteFinder)
            .getSemanticsData()
            .flagsCollection
            .isToggled,
        Tristate.isFalse,
        reason: '读屏节点的 toggled 状态必须跟随切换',
      );
      await _settlePersistedSetting(
        tester,
        'autoDeleteDeviceRecordings',
        false,
      );
      final saved = await _readSettings(tester);
      expect(saved['autoDeleteDeviceRecordings'], isFalse);
      expect(c.autoDeleteCalls, 1);
      expect(tester.takeException(), isNull);
    } finally {
      await _reanchorSettingsWrites(tester);
    }
    handle.dispose();
  });

  testWidgets('720x560：分类切换与滚动后仍可 Tab 与 Space 操作', (tester) async {
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final window = _FakeWindowPreferencesService();
    final c = await _pumpSettings(
      tester,
      loginItem: login,
      windowPreferences: window,
      size: const Size(720, 560),
    );
    try {
      expect(tester.takeException(), isNull);
      await _settle(
        tester,
        () =>
            find.byKey(_startupGroup).evaluate().isNotEmpty &&
            c.loginItemState != null &&
            c.settingsReady &&
            find.byKey(_silentStart).evaluate().isNotEmpty,
        reason: '底部启动分组加载完成',
      );
      await tester.pump();

      final silentSwitch = _switch(_silentStart);
      await _scrollContentTo(tester, 'general', silentSwitch, maxScrolls: 40);
      expect(tester.getRect(silentSwitch).bottom, lessThanOrEqualTo(560));
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await _tabTo(tester, silentSwitch, max: 120);
      expect(_focusWithin(silentSwitch), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(c.silentStart, isTrue, reason: '底部开关可由 Space 激活');
      await _settle(
        tester,
        () => window.calls.isNotEmpty,
        reason: '静默启动保存成功后调用窗口通道',
      );
      expect(window.calls.single, {
        'silentStart': true,
        'hideOnClose': true,
        'initial': false,
      });
      await _settlePersistedSetting(tester, 'silentStart', true);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);

      // 切到音频与设备分类，滚动到传输开关后仍可用 Tab 聚焦。
      await _goCategory(tester, SettingsCategory.audioDevice);
      await _settleSettingsControls(tester);
      final topSwitch = _switchInGroup('settings-transfer-group');
      expect(topSwitch, findsOneWidget);
      await _scrollContentTo(tester, 'audioDevice', topSwitch, maxScrolls: 60);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await _tabTo(tester, topSwitch, max: 160);
      expect(_focusWithin(topSwitch), isTrue);
      expect(tester.getRect(topSwitch).bottom, lessThanOrEqualTo(560));
      expect(tester.takeException(), isNull);
    } finally {
      await _reanchorSettingsWrites(tester);
    }
  });
}

class _CountingSettingsController extends RecorderController {
  _CountingSettingsController({
    required super.loginItemService,
    required super.windowPreferencesService,
  }) : super(loadPersistedState: false);

  int autoDeleteCalls = 0;

  @override
  void setAutoDeleteDeviceRecordings(bool value) {
    autoDeleteCalls++;
    super.setAutoDeleteDeviceRecordings(value);
  }
}

bool _isInteractiveControl(Widget widget) =>
    widget is Switch ||
    widget is ButtonStyleButton ||
    widget is TextField ||
    widget is PopupMenuButton ||
    (widget is InkWell &&
        widget.onTap != null &&
        widget.key is ValueKey<String> &&
        (widget.key! as ValueKey<String>).value.startsWith('settings-nav-'));

bool _isEnabledInteractiveControl(Widget widget) {
  if (widget is Switch) return widget.onChanged != null;
  if (widget is ButtonStyleButton) return widget.onPressed != null;
  if (widget is TextField) return widget.enabled ?? true;
  if (widget is PopupMenuButton) return widget.enabled;
  if (widget is InkWell) return widget.onTap != null;
  return false;
}

String _controlLabel(Element element, String fallback) {
  String? settingsKey(Key? key) =>
      key is ValueKey<String> && key.value.startsWith('settings-')
      ? key.value
      : null;
  final own = settingsKey(element.widget.key);
  if (own != null) return own;
  var label = fallback;
  element.visitAncestorElements((ancestor) {
    final found = settingsKey(ancestor.widget.key);
    if (found != null) {
      label = found;
      return false;
    }
    return true;
  });
  return label;
}

bool _focusWithin(Finder finder) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  final matches = finder.evaluate().toList();
  for (final match in matches) {
    if (match == context) return true;
    var found = false;
    context.visitAncestorElements((ancestor) {
      if (ancestor == match) {
        found = true;
        return false;
      }
      return true;
    });
    if (found) return true;
  }
  return false;
}

Future<void> _tabTo(WidgetTester tester, Finder target, {int max = 60}) async {
  for (var i = 0; i < max; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus never reached $target within $max Tab presses');
}

Future<void> _settlePersistedSetting(
  WidgetTester tester,
  String key,
  Object? expected,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (true) {
    final raw = await tester.runAsync(() async {
      if (!await _settingsFile.exists()) return null;
      return _settingsFile.readAsString();
    });
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded[key] == expected) return;
      } catch (_) {}
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for persisted setting $key == $expected');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
}

/// Mounts the real [SettingsScreen] with a controller that never loads the
/// developer's settings file. Platform services are injected fakes.
///
/// With [settleStartup] false it returns right after the first frame, so a
/// test can observe the pre-read state and complete a gated login-item read.
Future<RecorderController> _pumpSettings(
  WidgetTester tester, {
  required LoginItemService loginItem,
  WindowPreferencesService? windowPreferences,
  Size size = const Size(720, 3600),
  double textScale = 1,
  RecorderController? controller,
  File? bridgeLogFile,
  SettingsCategory category = SettingsCategory.general,
  bool settleStartup = true,
}) async {
  final c =
      controller ??
      RecorderController(
        loadPersistedState: false,
        loginItemService: loginItem,
        windowPreferencesService: windowPreferences,
      );
  addTearDown(c.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: c,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: SettingsScreen(
          key: UniqueKey(),
          initialCategory: category,
          bridgeLogFile: bridgeLogFile,
        ),
      ),
    ),
  );
  if (!settleStartup) return c;
  await tester.pump();
  // _StartupSection reads the login-item status in a post-frame callback only
  // when the lazy list has built that group.
  await _settle(
    tester,
    () =>
        find.byKey(_startupGroup).evaluate().isEmpty ||
        c.loginItemState != null,
    reason: '设置页读取登录项状态',
  );
  return c;
}

/// Waits until the settings controls that depend on service probes have
/// rendered (readback sleep and notification switches).
Future<void> _settleSettingsControls(WidgetTester tester) async {
  await _settle(tester, () {
    if (find
        .byKey(const ValueKey('settings-monitor-idle-sleep'))
        .evaluate()
        .isNotEmpty) {
      return true;
    }
    if (find
        .byKey(const ValueKey('settings-notify-master'))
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
  }, reason: '设置页的新开关渲染完成');
}

Finder _contentScrollable(String category) => find
    .descendant(
      of: find.byKey(ValueKey('settings-content-$category')),
      matching: find.byType(Scrollable),
    )
    .first;

Future<void> _goCategory(WidgetTester tester, SettingsCategory category) async {
  final target = find.byKey(ValueKey('settings-nav-${category.name}'));
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _scrollContentTo(
  WidgetTester tester,
  String category,
  Finder target, {
  int maxScrolls = 100,
}) async {
  await tester.scrollUntilVisible(
    target,
    300,
    scrollable: _contentScrollable(category),
    maxScrolls: maxScrolls,
  );
  await tester.pump();
}

/// Conditional wait that also lets real file I/O run under FakeAsync.
Future<void> _settle(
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
}

/// Simulates leaving the app and returning to the foreground (for example
/// after approving the login item in System Settings): inactive -> resumed.
void _resumeFromBackground(WidgetTester tester) {
  final binding = tester.binding;
  binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

/// Leaves the binding in the resumed state for the next test (the lifecycle is
/// process-wide state).
void _restoreLifecycleOnTeardown(WidgetTester tester) {
  addTearDown(() {
    final binding = tester.binding;
    if (binding.lifecycleState != AppLifecycleState.resumed) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
  });
}

/// The Switch inside one `_SettingsSwitch` row (tapping the row's text does
/// not toggle it).
Finder _switch(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(Switch));

/// The Switch inside one keyed settings group (rows without their own key).
Finder _switchInGroup(String groupKey) => find.descendant(
  of: find.byKey(ValueKey(groupKey)),
  matching: find.byType(Switch),
);

/// Text inside the 「启动与窗口」 group.
Finder _inStartup(String text) =>
    find.descendant(of: find.byKey(_startupGroup), matching: find.text(text));

String _textOf(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.byKey(key)).data!;

/// Reads the isolated app_settings.json without tripping FakeAsync.
Future<Map<String, dynamic>> _readSettings(WidgetTester tester) async {
  final raw = await tester.runAsync(() => _settingsFile.readAsString());
  expect(raw, isNotNull, reason: '设置文件必须已写入');
  return jsonDecode(raw!) as Map<String, dynamic>;
}

/// Hands the process-global settings save chain back to the root zone.
///
/// A save started inside one widget test belongs to that test's FakeAsync zone;
/// a later test chaining on the completed future would wait forever. Draining
/// and appending one root-zone no-op save keeps later tests able to persist.
///
/// The drain itself needs both halves of the test environment: real time for
/// the file I/O and a pumped fake queue for the save chain's continuations. A
/// plain `runAsync` around the drain never finishes for a fire-and-forget
/// write (for example one started by a settings switch), so alternate them.
Future<void> _reanchorSettingsWrites(WidgetTester tester) async {
  var drained = false;
  unawaited(
    AppSettingsStore.debugDrainPendingWrites().then((_) => drained = true),
  );
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!drained && DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  late Future<void> anchored;
  Zone.root.run(() {
    anchored = AppSettingsStore.save(const AppSettings());
  });
  try {
    // Best effort: never fail a test on the re-anchor itself.
    await tester.runAsync(
      () => anchored
          .timeout(const Duration(seconds: 2))
          .catchError((Object _) {}),
    );
  } catch (_) {}
}

class _FakeLoginItemService implements LoginItemService {
  _FakeLoginItemService(this.status);

  LoginItemState status;

  /// When set, [setEnabled] returns this state and the fake adopts it, which
  /// models a system that rejected the request.
  LoginItemState? statusAfterSet;

  /// When set, [setEnabled] waits on this gate so a widget test can observe
  /// the "in flight, not yet confirmed" UI state.
  Completer<LoginItemState>? setGate;

  /// When set, the next [readStatus] call waits on this gate and returns the
  /// state it completes with; the call itself is counted immediately.
  Completer<LoginItemState>? readGate;

  int readCalls = 0;
  final List<bool> setRequests = [];
  int openCalls = 0;
  bool openResult = true;

  @override
  Future<LoginItemState> readStatus() async {
    readCalls++;
    final gate = readGate;
    if (gate != null) {
      readGate = null;
      return gate.future;
    }
    return status;
  }

  @override
  Future<LoginItemState> setEnabled(bool enabled) async {
    setRequests.add(enabled);
    final gate = setGate;
    if (gate != null) return gate.future;
    final next = statusAfterSet;
    if (next != null) status = next;
    return status;
  }

  @override
  Future<bool> openSystemSettings() async {
    openCalls++;
    return openResult;
  }
}

class _FakeWindowPreferencesService implements WindowPreferencesService {
  final List<Map<String, Object?>> calls = [];

  @override
  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  }) async {
    calls.add({
      'silentStart': silentStart,
      'hideOnClose': hideOnClose,
      'initial': initial,
    });
  }

  @override
  Future<bool> startWindowDrag() async => false;

  @override
  Future<bool> titlebarDoubleClick() async => false;
}
