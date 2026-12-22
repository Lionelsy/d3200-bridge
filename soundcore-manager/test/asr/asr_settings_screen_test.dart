// ⑤ 设置页「实时转写」置灰契约（未配置/不可用 → 置灰；关闭 → 停服务回到默认关）
// + ⑥ 设置页上的密钥存储提示。
//
// 设置页的开关可用性由 **已保存的配置**（AsrSettings.hasBaseUrl）与
// AsrService 的外部健康状态共同决定（settings_screen.dart）：
//
//   available = configured && health ∈ {ready, stopped}
//   onChanged = available ? ... : null      // 置灰 = Switch.onChanged == null
//
// failed/unavailable/unknown/starting 一律置灰：只有确认可用的服务才允许
// 开启实时转写；录音主链路从不依赖这个开关。
//
// 本文件用真实 `AsrService.instance`（设置页直接读它，无法注入）+ 独立
// AppPaths 根目录里的 `asr_settings.json` 驱动状态，不 spawn、不碰 Keychain。
// 只有「打开开关」那一步会真的探测 HTTP，用 FakeAsrServer 提供确定应答。
// 所有等待都是条件轮询（[settleAsync]），没有固定 sleep 赌时序。
//
// 已记录的实现偏差（不写成断言，见交付说明）：
//   「关闭置灰」在本实现里没有额外控件可灰：显式关闭后 health=stopped，
//   开关回到关闭态但保持可再次打开。用例验证的是「关闭 = 停服务 + 回默认关」
//   这一条真实契约，不虚构一个不存在的置灰按钮。
//
// 本文件后半段补充：
//   * 「重新检查服务」：failed/unavailable/stopped 可点、starting 禁用、
//     探测成功只回到 stopped（不自动开启、不写配置）、失败保留 detail 与置灰；
//   * 保存失败：真实错误透出、旧配置/旧文件不被改写、修复后可重试；
//   * 分片/超时校验：非法与越界阻止保存，合法边界原样落盘；
//   * 旧配置 fromJson clamp 后仍可保存为合法值。
//
// 注意：保存链路是 AsrSettingsStore 的进程级静态 Future，晚注册的 listener
// 由「未来创建时所在的 zone」调度；widget 测试的 FakeAsync zone 结束后不再
// pump。每个触发保存的用例结尾都调用 [_settleAndReanchorSaves] 把链交还
// root zone，否则后一个保存用例会永远等不到前一个用例遗留的微任务。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/state/asr_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;
late File _settingsFile;

const _asrGroup = ValueKey('settings-asr-group');
const _urlField = ValueKey('settings-asr-base-url');
const _apiKeyField = ValueKey('settings-asr-api-key');
const _saveButton = ValueKey('settings-asr-save');
const _recheckButton = ValueKey('settings-asr-recheck');
const _chunkField = ValueKey('settings-asr-chunk-seconds');
const _timeoutField = ValueKey('settings-asr-timeout-ms');
const _modeField = ValueKey('settings-asr-mode');
const _protocolField = ValueKey('settings-asr-protocol');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 给所有 HttpClient 装了「一律 400」的 mock；打开开关要探测
  // 本机 FakeAsrServer，必须恢复真实 loopback 连接。
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_settings_ui_');
    _settingsFile = File(
      p.join(_root.root.path, AppPaths.appDirName, 'asr_settings.json'),
    );
  });

  tearDownAll(() async {
    await AsrService.instance.stop();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    // singleton 是本文件内的共享状态：每个用例都从「未启动、无配置」开始。
    await AsrService.instance.stop();
    // 上一个用例可能把一次保存留在已经结束的 FakeAsync zone 里（永不完成），
    // 与 removeAppTestRoot 同款：限时排水，绝不让 teardown 卡死下一个用例。
    try {
      await AsrSettingsStore.debugDrainPendingWrites().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {}
    AsrSettingsStore.debugFileOverride = null;
    if (await _settingsFile.exists()) await _settingsFile.delete();
    // The schema-2 profile document and its secret/journal markers
    // live next to the legacy settings file. Clear every shape so a migrated
    // profile from one test cannot shadow the next test's legacy fixture.
    final appDir = _settingsFile.parent;
    for (final name in <String>[
      'asr_profiles.json',
      'asr_profiles.json.tmp',
      'asr_profiles.json.corrupt',
      'asr_secret_save.json',
      'asr_secret_save.json.tmp',
      'asr_settings.json.tmp',
    ]) {
      final entity = File(p.join(appDir.path, name));
      if (await entity.exists()) {
        await entity.delete();
      } else {
        final dir = Directory(p.join(appDir.path, name));
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    }
    final secretsDir = Directory(p.join(appDir.path, 'asr_secrets'));
    if (await secretsDir.exists()) {
      await secretsDir.delete(recursive: true);
    }
  });

  tearDown(clearSettingsSurfaceIsolation);

  testWidgets('未配置：开关置灰、提示填写地址、点击不产生配置', (tester) async {
    final c = await _pumpSettings(tester);

    final sw = tester.widget<Switch>(_asrSwitch());
    expect(sw.onChanged, isNull, reason: '未配置 → 置灰（onChanged == null）');
    expect(sw.value, isFalse, reason: '未配置时开关不得显示为开');

    // Visual contract: the ASR row uses the same compact switch as the rest of
    // the settings page — 40×24 slot flush with the content column, even while
    // disabled.
    final slot = find.descendant(
      of: find.byKey(_asrGroup),
      matching: find.byType(AppSwitch),
    );
    expect(slot, findsOneWidget, reason: 'ASR 行使用紧凑 AppSwitch');
    expect(
      tester.getSize(slot),
      const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
      reason: 'ASR 开关槽 40×24，与设置页其他开关一致',
    );
    expect(
      tester.getTopRight(slot).dx,
      closeTo(tester.getTopRight(find.byKey(_asrGroup)).dx, 0.01),
      reason: '置灰开关也右缘贴内容列',
    );
    final asrTitle = tester.widget<Text>(find.text('录音实时转文字')).style!;
    expect(asrTitle.fontSize, 13, reason: '行标题用 AppType.rowTitle 13/18');
    expect(asrTitle.fontWeight, FontWeight.w600);
    expect(asrTitle.color, AppColors.textPrimary);
    expect(
      _textInside('先在下面填写 ASR 服务地址'),
      findsOneWidget,
      reason: '置灰必须给出可执行的下一步',
    );
    expect(
      _textInside('未配置 ASR 服务地址'),
      findsOneWidget,
      reason: '健康原因来自 AsrService.healthDetail，不是设置页自造文案',
    );
    expect(
      tester.widget<Text>(_textInside('未配置 ASR 服务地址')).style?.color,
      AppColors.textSecondary,
      reason: '未配置不是告警态：副标题保持次要色，不染 warning/danger',
    );
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.unavailable,
      reason: '未配置 = unavailable（置灰依据）',
    );

    // 置灰的 Switch 不接受点击：tap 后不翻、不发设置、不落文件。
    await tester.tap(_asrSwitch());
    await tester.pump();
    expect(c.asrEnabled, isFalse, reason: '置灰点击不得改变内存开关');
    expect(
      await tester.runAsync(() => _settingsFile.exists()),
      isFalse,
      reason: '置灰状态不得顺手写出 asr_settings.json',
    );

    // 未配置态下点「快速预设」只填表单——不写盘、不探测。
    final preset = find.byKey(const ValueKey('settings-asr-preset-groq'));
    await tester.ensureVisible(preset);
    await tester.pump();
    await tester.tap(preset);
    await tester.pump();
    expect(
      tester.widget<TextField>(_textField(_urlField)).controller!.text,
      'https://api.groq.com/openai',
      reason: '正控：点预设确实填了表单（否则下面两条负断言是空跑）',
    );
    expect(
      await tester.runAsync(() => _settingsFile.exists()),
      isFalse,
      reason: '选预设不得写 asr_settings.json',
    );
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.unavailable,
      reason: '选预设不得触发探测：未配置仍是 unavailable',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('520 窄窗与 2.0×：ASR 开关槽 40×24、右缘贴内容列', (tester) async {
    // 1.0× narrow: 520 - 24 = 496 content-column right edge.
    await _pumpSettings(tester, size: const Size(520, 1600));
    var groupRight = tester.getTopRight(find.byKey(_asrGroup)).dx;
    expect(groupRight, closeTo(496, 0.01), reason: '窄窗内容列右缘');
    var slot = find.descendant(
      of: find.byKey(_asrGroup),
      matching: find.byType(AppSwitch),
    );
    expect(
      tester.getSize(slot),
      const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
      reason: '窄窗下 ASR 开关槽仍是 40×24',
    );
    expect(
      tester.getTopRight(slot).dx,
      closeTo(groupRight, 0.01),
      reason: '窄窗下 ASR 开关右缘贴内容列',
    );
    expect(tester.takeException(), isNull);

    // 2.0×: the slot is fixed-size, so only the text grows.
    await _pumpSettings(tester, size: const Size(520, 1600), textScale: 2);
    groupRight = tester.getTopRight(find.byKey(_asrGroup)).dx;
    slot = find.descendant(
      of: find.byKey(_asrGroup),
      matching: find.byType(AppSwitch),
    );
    expect(
      tester.getSize(slot),
      const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
      reason: '2.0× 下开关槽不随字号放大',
    );
    expect(
      tester.getTopRight(slot).dx,
      closeTo(groupRight, 0.01),
      reason: '2.0× 下开关右缘仍贴内容列',
    );
    expect(
      tester.getTopLeft(slot).dy,
      closeTo(tester.getTopLeft(find.text('录音实时转文字')).dy, 0.01),
      reason: '2.0× 下开关仍与标题首行同顶',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务地址无效（非 http/ws）：置灰并显示具体原因', (tester) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(enabled: false, baseUrl: 'ftp://127.0.0.1:1'),
      ),
    );
    final c = await _pumpSettings(tester);

    expect(
      tester.widget<Switch>(_asrSwitch()).onChanged,
      isNull,
      reason: '非法 URL = 配置错误 → 置灰（fail-closed）',
    );
    expect(
      _textInside('ASR 服务地址无效'),
      findsOneWidget,
      reason: '原因要能区分「没填」与「填错了」',
    );
    expect(
      tester.widget<Text>(_textInside('ASR 服务地址无效')).style?.color,
      AppColors.textSecondary,
      reason: '未配置（含非法地址）沿用次要色，告警色只给已配置后的失败',
    );
    expect(AsrService.instance.health.value, AsrServiceHealth.unavailable);
    expect(c.asrEnabled, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已配置有效地址：开关可用（本地判定，不联网），默认关', (tester) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
      ),
    );
    final c = await _pumpSettings(tester);

    final sw = tester.widget<Switch>(_asrSwitch());
    expect(sw.onChanged, isNotNull, reason: '配置合法地址后开关必须可点（不需要先联网探测）');
    expect(sw.value, isFalse, reason: '本次运行未开启');
    expect(c.asrEnabled, isFalse);
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.stopped,
      reason: '已配置但未启动 = stopped（可开启），不是 unknown/unavailable',
    );
    expect(
      _textInside('开启后录音中实时显示文字初稿，结束后整段精修。默认关闭。'),
      findsOneWidget,
      reason: '关闭态必须说明这个开关做什么、默认是什么',
    );
    expect(
      tester
          .widget<Text>(_textInside('开启后录音中实时显示文字初稿，结束后整段精修。默认关闭。'))
          .style
          ?.color,
      AppColors.textSecondary,
      reason: 'stopped 是正常可开启态，副标题不得用告警色',
    );
    expect(
      tester.widget<TextField>(_textField(_urlField)).controller!.text,
      'http://127.0.0.1:8390',
      reason: '已保存的地址回填到输入框',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存服务配置后：开关从置灰变为可用，JSON 落盘且无 API Key', (tester) async {
    final server = (await tester.runAsync(FakeAsrServer.start))!;
    addTearDown(server.close);

    // 未配置 → 置灰。
    await _pumpSettings(tester);
    expect(tester.widget<Switch>(_asrSwitch()).onChanged, isNull);

    await tester.enterText(_textField(_urlField), server.baseUrl);
    await tester.ensureVisible(find.byKey(_saveButton));
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();

    // 保存链路走真实文件写入（原子 tmp+rename）：用条件等待推进 FakeAsync。
    await _settleAsync(
      tester,
      () => find.text('已保存。').evaluate().isNotEmpty,
      reason: '保存完成的 SnackBar 出现',
    );
    await tester.pump();

    final sw = tester.widget<Switch>(_asrSwitch());
    expect(sw.onChanged, isNotNull, reason: '保存合法地址后开关解灰');
    expect(sw.value, isFalse, reason: '保存配置不等于开启转写');
    expect(
      _textInside('先在下面填写 ASR 服务地址'),
      findsNothing,
      reason: '配置完成后「先填写」提示消失',
    );

    final saved = await tester.runAsync(() => _settingsFile.readAsString());
    expect(saved, isNotNull);
    expect(saved!, contains(server.baseUrl));
    final json = jsonDecode(saved) as Map<String, dynamic>;
    expect(
      json.containsKey('enabled'),
      isFalse,
      reason: '保存配置不顺带开启：false 不落盘（fail-closed，只有 true 才写）',
    );
    expect(json.containsKey('apiKey'), isFalse, reason: 'JSON 永不携带密钥');
    expect(json['protocol'], 'openai', reason: '默认协议 OpenAI 兼容会随配置落盘');
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('语言选择：修改后保存落盘，重新进入时原样回填', (tester) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          language: 'zh',
          mode: AsrMode.batch,
        ),
      ),
    );
    await _pumpSettings(tester);
    const languageKey = ValueKey('settings-asr-language');
    expect(
      tester.widget<TextField>(_textField(languageKey)).controller!.text,
      'zh',
      reason: '已保存的语言回填到输入框',
    );
    await _enterAsr(tester, languageKey, 'en');
    final save = find.byKey(_saveButton);
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    await _settleAsync(
      tester,
      () => find.text('已保存。').evaluate().isNotEmpty,
      reason: '保存语言后的 SnackBar',
    );
    await tester.pump();
    final saved = await tester.runAsync(() => _settingsFile.readAsString());
    expect(saved, isNotNull);
    final json = jsonDecode(saved!) as Map<String, dynamic>;
    expect(json['language'], 'en', reason: '保存后的语言写入 asr_settings.json');
    await _pumpSettings(tester);
    expect(
      tester.widget<TextField>(_textField(languageKey)).controller!.text,
      'en',
      reason: '重新进入设置页回填已保存的语言',
    );
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开开关：探测成功才开；关闭开关：立即停服务且刷新状态', (tester) async {
    final server = (await tester.runAsync(FakeAsrServer.start))!;
    addTearDown(server.close);
    await tester.runAsync(
      () => _writeSettings(
        AsrSettings(
          enabled: false,
          baseUrl: server.baseUrl,
          mode: AsrMode.batch,
        ),
      ),
    );
    final c = await _pumpSettings(tester);

    // 打开：probe（/health + /v1/models）成功后才把内存开关置真。
    // 用真实点击（fake-async zone）而不是 runAsync 里直接调 controller：
    // setAsrEnabled() 的持久化是 unawaited 的，在 runAsync 里发起的保存链
    // 会随该 zone 结束而丢失，毒死后面所有保存用例。
    await tester.tap(_asrSwitch());
    await tester.pump();
    await _settleAsync(
      tester,
      () =>
          c.asrEnabled &&
          AsrService.instance.health.value == AsrServiceHealth.ready,
      reason: '探测通过并连接（批量模式）',
    );
    await tester.pump();
    expect(c.asrEnabled, isTrue);
    expect(tester.widget<Switch>(_asrSwitch()).value, isTrue);
    expect(
      server.getPaths,
      containsAllInOrder(const ['/health', '/v1/models']),
      reason: '开关打开前必须真的探测服务',
    );

    // 关闭：停服务、清实时展示、健康回到 stopped，开关回落到关闭态。
    await tester.tap(_asrSwitch());
    await tester.pump();
    await _settleAsync(
      tester,
      () =>
          !c.asrEnabled &&
          AsrService.instance.health.value == AsrServiceHealth.stopped,
      reason: '关闭开关后停服务',
    );
    await tester.pump();
    expect(c.asrEnabled, isFalse);
    expect(tester.widget<Switch>(_asrSwitch()).value, isFalse);
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.stopped,
      reason: '显式关闭 = stopped（不是 unavailable，开关仍可再次打开）',
    );
    expect(_textInside('ASR 服务已就绪'), findsNothing, reason: '关闭后不得残留「已就绪」状态');
    expect(
      _textInside('开启后录音中实时显示文字初稿，结束后整段精修。默认关闭。'),
      findsOneWidget,
      reason: '关闭后回到默认关文案',
    );

    // 「不得发生」断言的观察窗（不是同步手段）：关闭后 30 ms 内不得有请求。
    final requestsAfterStop = server.requests.length;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    expect(
      server.requests.length,
      requestsAfterStop,
      reason: '关闭后不得再有任何 ASR 请求（无后台轮询）',
    );
    // setAsrEnabled() 的持久化是 unawaited 的：在本用例内把静态保存链排干，
    // 否则链上的完成回调会随用例的 FakeAsync zone 一起消失，毒死后续保存。
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务不可达：failed → 开关置灰，controller fail-closed，录音入口不依赖它', (
    tester,
  ) async {
    // 拿一个刚释放的端口：连接必然被拒绝，探测快速失败、不挂在超时上。
    final deadPort = (await tester.runAsync(() async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      return port;
    }))!;

    await tester.runAsync(
      () => _writeSettings(
        AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:$deadPort',
          mode: AsrMode.batch,
        ),
      ),
    );
    final c = await _pumpSettings(tester);
    // 录音门的真实基线（未连设备时本身就是 false）：只断言 ASR 不改变它。
    final canStartBefore = c.canStartRecording;
    final statusBefore = c.statusMessage;

    await tester.runAsync(() => c.setAsrEnabled(true));
    await tester.pump();

    expect(c.asrEnabled, isFalse, reason: '不可达 → 开关保持关（fail-closed）');
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.failed,
      reason: '传输失败 = failed（session-lost 信号），不是静默',
    );
    expect(
      AsrService.instance.healthDetail.value,
      contains('/health'),
      reason: '失败原因必须指向具体探测端点',
    );
    final sw = tester.widget<Switch>(_asrSwitch());
    expect(
      sw.onChanged,
      isNull,
      reason: '服务不可达（health=failed）→ 开关必须置灰，不能停在可点击的 starting/failed',
    );
    expect(sw.value, isFalse);
    // 置灰状态点击不得改变任何状态。
    await tester.tap(_asrSwitch());
    await tester.pump();
    expect(c.asrEnabled, isFalse, reason: '置灰点击不得重新发起探测');
    expect(c.canStartRecording, canStartBefore, reason: 'ASR 探测失败不改变录音门');
    expect(c.statusMessage, statusBefore, reason: 'ASR 健康不写录音状态文案');
    expect(c.recording, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已存 Key 的三种落点提示：Keychain / 容器 0600 文件 / 内存兜底（UI 侧）', (
    tester,
  ) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
        ),
      ),
    );
    await _pumpSettings(tester);
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).decoration!.hintText,
      '已保存到 Keychain；留空保持不变',
      reason: 'Keychain 路径：输入框只显示占位提示，不回显密钥',
    );
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isTrue,
      reason: 'API Key 输入必须遮挡',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-clear-key')),
      findsOneWidget,
    );
    expect(_textInside('只保存在本进程内存'), findsNothing);

    // 同一设置文件换成内存后端：必须明确提示重启需重填。
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
        ),
      ),
    );
    await tester.runAsync(() => AsrService.instance.stop());
    await _pumpSettings(tester);
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).decoration!.hintText,
      contains('重启后需重新填写'),
    );
    expect(
      _textInside('只保存在本进程内存'),
      findsOneWidget,
      reason: '内存回退 = 明确的警告，不是静默降级',
    );

    // 同一设置文件换成容器 0600 文件：ad-hoc 沙箱重启后无需重填。
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          apiKeyRef: AsrSettings.apiKeyRefFile,
        ),
      ),
    );
    await tester.runAsync(() => AsrService.instance.stop());
    await _pumpSettings(tester);
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).decoration!.hintText,
      contains('0600'),
    );
    expect(
      _textInside('App 容器内'),
      findsWidgets,
      reason: '容器文件回退要说明落点与权限，且不提示重启重填',
    );
    expect(_textInside('只保存在本进程内存'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // ── 清除已保存 Key：可标记 / 可取消 / 输入新 Key 自动撤销 ─────────────

  testWidgets('清除已保存的 API Key：可标记、可取消，输入新 Key 自动撤销', (tester) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
        ),
      ),
    );
    await _pumpSettings(tester);

    const clearButton = ValueKey('settings-asr-clear-key');
    const pending = ValueKey('settings-asr-clear-key-pending');
    const cancel = ValueKey('settings-asr-clear-key-cancel');

    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).onChanged,
      isNotNull,
      reason: '输入新 Key 必须能撤销待清除标记（onChanged 已接线）',
    );
    expect(find.byKey(clearButton), findsOneWidget);
    expect(find.byKey(pending), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(_saveButton),
        matching: find.text('保存服务配置'),
      ),
      findsOneWidget,
      reason: '主操作按钮保持「保存服务配置」文案与位置（行尾主操作）',
    );
    expect(
      tester.getTopRight(find.byKey(_saveButton)).dx,
      closeTo(tester.getTopRight(find.byKey(_asrGroup)).dx, 0.5),
      reason: '保存按钮右对齐到分组右缘（主操作在行尾）',
    );

    await tester.ensureVisible(find.byKey(clearButton));
    await tester.pump();
    // Row-end secondary action: 32 pt tall and flush with the group's right
    // edge (same column as the save button).
    expect(
      tester.getSize(find.byKey(clearButton)).height,
      closeTo(AppLayout.controlMd, 0.01),
      reason: '「清除已保存的 API Key」是 32pt 次级操作',
    );
    expect(
      tester.getTopRight(find.byKey(clearButton)).dx,
      closeTo(tester.getTopRight(find.byKey(_asrGroup)).dx, 0.01),
      reason: '清除入口与保存按钮同一右缘',
    );
    await tester.tap(find.byKey(clearButton));
    await tester.pump();
    expect(
      find.byKey(clearButton),
      findsNothing,
      reason: '标记后隐藏原清除按钮，同一区域不能出现两个清除控件',
    );
    expect(find.byKey(pending), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(pending),
        matching: find.text('保存后将清除 API Key'),
      ),
      findsOneWidget,
      reason: '标记后必须明确「保存后」才清除，而不是立即清除',
    );
    expect(
      tester.widget<Text>(find.text('保存后将清除 API Key')).style?.fontSize,
      12,
      reason: '待清除说明是次要文案（AppType.secondary 12/16）',
    );
    expect(find.byKey(cancel), findsOneWidget);
    expect(
      tester.getSize(find.byKey(cancel)).height,
      closeTo(AppLayout.controlMd, 0.01),
      reason: '待清除行的「取消」也是 32pt 次级操作',
    );
    expect(
      tester.getTopRight(find.byKey(cancel)).dx,
      closeTo(tester.getTopRight(find.byKey(_asrGroup)).dx, 0.01),
      reason: '「取消」右缘贴内容列，与保存/清除同一列',
    );

    await tester.tap(find.byKey(cancel));
    await tester.pump();
    expect(find.byKey(pending), findsNothing, reason: '取消后不再声明将清除');
    expect(find.byKey(clearButton), findsOneWidget, reason: '取消后恢复可再次标记');

    // 标记后输入新 Key：保存走覆盖而不是清除，因此整块清除区域隐藏。
    await tester.ensureVisible(find.byKey(clearButton));
    await tester.pump();
    await tester.tap(find.byKey(clearButton));
    await tester.pump();
    expect(find.byKey(pending), findsOneWidget);
    await _enterAsr(tester, _apiKeyField, 'sk-new-key');
    expect(
      find.byKey(pending),
      findsNothing,
      reason: '输入新 Key 自动撤销「保存后将清除」的标记',
    );
    expect(
      find.byKey(clearButton),
      findsNothing,
      reason: '输入框有内容时保存会覆盖，不再显示清除入口',
    );
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).controller!.text,
      'sk-new-key',
    );

    // 用户清空输入：清除入口回来，且保持「未标记」。
    await _enterAsr(tester, _apiKeyField, '');
    expect(find.byKey(clearButton), findsOneWidget);
    expect(find.byKey(pending), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // ── 显式「重新检查服务」 ─────────────────────────────────────

  testWidgets('stopped：重新检查可用；探测中（starting）禁用；成功解灰且不自动开启', (tester) async {
    // /health 延迟应答，给「starting 期间按钮禁用」一个确定、可观察的窗口。
    final slow = (await tester.runAsync(_SlowAsrServer.start))!;
    addTearDown(slow.close);
    await tester.runAsync(
      () => _writeSettings(
        AsrSettings(enabled: false, baseUrl: slow.baseUrl, mode: AsrMode.batch),
      ),
    );
    final c = await _pumpSettings(tester);
    final bytesBefore = (await tester.runAsync(
      () => _settingsFile.readAsString(),
    ))!;

    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.stopped,
      reason: '已配置但未启动 = 可检查',
    );
    expect(
      _recheckWidget(tester).onPressed,
      isNotNull,
      reason: 'stopped 时「重新检查服务」必须可点',
    );
    expect(
      find.descendant(
        of: find.byKey(_asrGroup),
        matching: find.text('重新检查服务'),
      ),
      findsOneWidget,
    );
    expect(
      tester.getTopRight(_recheckButtonFinder()).dx,
      closeTo(tester.getTopRight(find.byKey(_asrGroup)).dx, 0.5),
      reason: '「重新检查服务」是行尾次级操作，与保存按钮同一右缘',
    );
    expect(
      tester.getSize(_recheckButtonFinder()).height,
      closeTo(AppLayout.controlMd, 0.01),
      reason: '「重新检查服务」固定 32pt 高（与其它行尾次级操作一致）',
    );
    expect(
      _textInside('只验证连通性，不会自动开启转写，也不会启动服务。'),
      findsOneWidget,
      reason: '按钮旁必须说明它不会开启转写/启动服务',
    );

    await tester.ensureVisible(_recheckButtonFinder());
    await tester.tap(_recheckButtonFinder());
    await tester.pump();
    expect(
      _recheckWidget(tester).onPressed,
      isNull,
      reason: '探测请求已发出 → 按钮立刻禁用（防双击）',
    );
    expect(_textInside('正在检查…'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byKey(_saveButton)).onPressed,
      isNull,
      reason: '探测中保存按钮也禁用，避免并发写配置',
    );

    // 进入真实的 starting：AsrService 已发 /health，但服务端仍在延迟。
    await _settleAsync(
      tester,
      () => AsrService.instance.health.value == AsrServiceHealth.starting,
      reason: 'probe 进入 starting',
    );
    expect(
      _recheckWidget(tester).onPressed,
      isNull,
      reason: 'starting 期间按钮保持禁用',
    );
    expect(_textInside('正在检查…'), findsOneWidget);

    await _settleAsync(
      tester,
      () =>
          AsrService.instance.health.value == AsrServiceHealth.stopped &&
          _recheckWidget(tester).onPressed != null,
      reason: '探测成功回到 stopped',
    );
    expect(
      AsrService.instance.healthDetail.value,
      contains('ASR 服务可用（批量）'),
      reason: '成功原因写回 healthDetail（stopped 副标题不展示 detail）',
    );
    final sw = tester.widget<Switch>(_asrSwitch());
    expect(sw.onChanged, isNotNull, reason: '探测成功 → 开关恢复可切换（内部状态恢复）');
    expect(sw.value, isFalse, reason: '重新检查不得自动打开开关');
    expect(c.asrEnabled, isFalse, reason: '重新检查不得改动 controller 开关');
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.stopped,
      reason: '没有 start()：成功只是 stopped，不是 ready',
    );
    expect(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
      bytesBefore,
      reason: '重新检查不得写设置文件（不落盘 enabled）',
    );
    expect(c.recording, isFalse);
    expect(
      AsrService.instance.settings.enabled,
      isFalse,
      reason: '重新检查不得把 enabled=true 提交到服务配置',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed：重新检查仍失败时保持置灰并保留探测详情，按钮可再次重试', (tester) async {
    // 服务端 500：确定性失败（非鉴权 → failed），且走真实 loopback 往返，
    // 在 FakeAsync + runAsync 下能稳定完成（裸 dead port 的 connect 错误
    // 在 fake zone 里不会稳定落地）。
    final server = (await tester.runAsync(FakeAsrServer.start))!;
    addTearDown(server.close);
    server.healthStatus = 500;
    server.modelsStatus = 500;

    await tester.runAsync(
      () => _writeSettings(
        AsrSettings(
          enabled: false,
          baseUrl: server.baseUrl,
          mode: AsrMode.batch,
        ),
      ),
    );
    final c = await _pumpSettings(tester);
    final bytesBefore = (await tester.runAsync(
      () => _settingsFile.readAsString(),
    ))!;
    final canStartBefore = c.canStartRecording;
    final statusBefore = c.statusMessage;

    // Drive the probe through the real switch in the fake-async zone. Do not
    // mix a runAsync-driven probe with a later tap-driven probe in one test:
    // the shared HttpClient's pooled connection then never settles.
    await tester.tap(_asrSwitch());
    await tester.pump();
    await _settleAsync(
      tester,
      () => AsrService.instance.health.value == AsrServiceHealth.failed,
      reason: '打开开关探测失败 → failed',
    );
    // 条件轮询只看健康值；再 pump 一帧让副标题与「重新检查服务」按钮跟上。
    await tester.pump();
    expect(AsrService.instance.health.value, AsrServiceHealth.failed);
    expect(c.asrEnabled, isFalse);
    expect(
      tester.widget<Switch>(_asrSwitch()).onChanged,
      isNull,
      reason: 'failed → 开关置灰',
    );
    expect(
      _recheckWidget(tester).onPressed,
      isNotNull,
      reason: 'failed 时「重新检查服务」必须可用',
    );

    await tester.ensureVisible(_recheckButtonFinder());
    await tester.tap(_recheckButtonFinder());
    await tester.pump();
    expect(_recheckWidget(tester).onPressed, isNull, reason: '第二次探测进行中 → 按钮禁用');
    await _settleAsync(
      tester,
      () => _recheckWidget(tester).onPressed != null,
      reason: '第二次探测结束',
    );

    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.failed,
      reason: '仍然不可达 → 保持 failed（不报假绿）',
    );
    expect(
      AsrService.instance.healthDetail.value,
      contains('/health'),
      reason: '失败原因必须指向具体探测端点',
    );
    expect(
      _textInside('/health'),
      findsOneWidget,
      reason: 'failed 副标题展示 healthDetail，详情不丢',
    );
    final failureSubtitle = tester.widget<Text>(_textInside('/health'));
    expect(
      failureSubtitle.style?.color,
      AppColors.danger,
      reason: '已配置服务的会话失败原因用 danger 色，而不是普通次要说明',
    );
    expect(failureSubtitle.maxLines, isNull, reason: '长探测原因必须完整换行，不能省略');
    expect(failureSubtitle.overflow, isNull);
    expect(
      tester.widget<Switch>(_asrSwitch()).onChanged,
      isNull,
      reason: '失败保留置灰',
    );
    expect(
      _recheckWidget(tester).onPressed,
      isNotNull,
      reason: '失败后仍允许再次重试（不是死区）',
    );
    expect(c.asrEnabled, isFalse);
    expect(c.canStartRecording, canStartBefore, reason: 'ASR 探测不改变录音门');
    expect(c.statusMessage, statusBefore, reason: 'ASR 健康不写录音状态文案');
    expect(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
      bytesBefore,
      reason: '重新检查失败不得改写设置文件',
    );
    expect(c.recording, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unavailable（鉴权失败）：按钮出现可用；详情保留；修好后重新检查成功', (tester) async {
    final server = (await tester.runAsync(FakeAsrServer.start))!;
    addTearDown(server.close);
    server.modelsStatus = 401;
    await tester.runAsync(
      () => _writeSettings(
        AsrSettings(
          enabled: false,
          baseUrl: server.baseUrl,
          mode: AsrMode.batch,
        ),
      ),
    );
    final c = await _pumpSettings(tester);
    final bytesBefore = (await tester.runAsync(
      () => _settingsFile.readAsString(),
    ))!;

    // Same zone discipline as the failed case: drive both probes through the
    // switch/button instead of mixing runAsync with a later tap.
    await tester.tap(_asrSwitch());
    await tester.pump();
    await _settleAsync(
      tester,
      () => AsrService.instance.health.value == AsrServiceHealth.unavailable,
      reason: '打开开关探测鉴权失败 → unavailable',
    );
    // 条件轮询只看健康值；再 pump 一帧让副标题与「重新检查服务」按钮跟上。
    await tester.pump();
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.unavailable,
      reason: '/v1/models 401 = 配置/鉴权错误 → unavailable',
    );
    expect(AsrService.instance.healthDetail.value, contains('鉴权失败（HTTP 401）'));
    expect(
      _textInside('ASR 服务鉴权失败'),
      findsOneWidget,
      reason: 'unavailable 副标题展示 healthDetail',
    );
    expect(
      tester.widget<Text>(_textInside('ASR 服务鉴权失败')).style?.color,
      AppColors.warning,
      reason: '鉴权/配置问题用 warning 色，与 failed 的 danger 区分',
    );
    expect(tester.widget<Switch>(_asrSwitch()).onChanged, isNull);
    expect(
      _recheckWidget(tester).onPressed,
      isNotNull,
      reason: 'unavailable 时「重新检查服务」必须可用',
    );

    // 仍然 401：再次检查保持 unavailable/置灰，详情不丢。
    await tester.ensureVisible(_recheckButtonFinder());
    await tester.tap(_recheckButtonFinder());
    await tester.pump();
    expect(_recheckWidget(tester).onPressed, isNull);
    await _settleAsync(
      tester,
      () => _recheckWidget(tester).onPressed != null,
      reason: '第二次探测结束',
    );
    expect(AsrService.instance.health.value, AsrServiceHealth.unavailable);
    expect(
      AsrService.instance.healthDetail.value,
      contains('鉴权失败'),
      reason: '失败保留 detail，不被泛化文案覆盖',
    );
    expect(tester.widget<Switch>(_asrSwitch()).onChanged, isNull);
    expect(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
      bytesBefore,
    );

    // 修好鉴权：重新检查成功 → stopped，开关解灰，但仍未开启。
    server.modelsStatus = 200;
    await tester.tap(_recheckButtonFinder());
    await tester.pump();
    await _settleAsync(
      tester,
      () =>
          AsrService.instance.health.value == AsrServiceHealth.stopped &&
          _recheckWidget(tester).onPressed != null,
      reason: '鉴权修好后探测成功',
    );
    expect(AsrService.instance.healthDetail.value, contains('ASR 服务可用（批量）'));
    final sw = tester.widget<Switch>(_asrSwitch());
    expect(sw.onChanged, isNotNull, reason: '成功 → 开关恢复可切换');
    expect(sw.value, isFalse);
    expect(c.asrEnabled, isFalse);
    expect(AsrService.instance.settings.enabled, isFalse);
    expect(
      server.sawStreamRequest,
      isFalse,
      reason: '重新检查/批量模式不得打开 /v1/stream',
    );
    expect(server.transcriptionRequests, 0, reason: '只探测，不上传音频');
    expect(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
      bytesBefore,
      reason: '成功也不落盘（未开启）',
    );
    expect(c.recording, isFalse);
    expect(tester.takeException(), isNull);
  });

  // ── 保存失败可观察 ──────────────────────────────────────────────

  testWidgets('保存失败：显示真实错误、不回写新配置；修复后再次保存成功', (tester) async {
    const oldUrl = 'http://127.0.0.1:8390';
    const newUrl = 'http://127.0.0.1:8391';
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: oldUrl,
          mode: AsrMode.batch,
          chunkSeconds: 9,
          timeoutMs: 4000,
        ),
      ),
    );
    final c = await _pumpSettings(tester);
    final oldBytes = (await tester.runAsync(
      () => _settingsFile.readAsString(),
    ))!;
    expect(AsrService.instance.settings.baseUrl, oldUrl);

    await _enterAsr(tester, _urlField, newUrl);
    await _enterAsr(tester, _chunkField, '12');
    await _enterAsr(tester, _timeoutField, '5000');

    // 写设置链路的确定性故障：<settings>.tmp 被一个目录占位，写临时文件必失败。
    final tmpPath = '${_settingsFile.path}.tmp';
    await tester.runAsync(() => Directory(tmpPath).create(recursive: true));
    addTearDown(() async {
      final dir = Directory(tmpPath);
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    await tester.ensureVisible(find.byKey(_saveButton));
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();
    await _settleAsync(
      tester,
      () => _snackTexts(tester).any((t) => t.contains('配置保存失败')),
      reason: '保存失败提示出现',
    );
    await tester.pump();

    expect(find.text('已保存。'), findsNothing, reason: '失败绝不能报「已保存」');
    final failure = _snackTexts(tester).firstWhere((t) => t.contains('配置保存失败'));
    expect(
      failure,
      contains('FileSystemException'),
      reason: '要展示真实底层错误，而不是泛泛的「保存失败」',
    );
    // 字段保留用户输入（用户可修正后重试），但旧配置/旧文件不得被改。
    expect(
      tester.widget<TextField>(_textField(_urlField)).controller!.text,
      newUrl,
    );
    expect(
      tester.widget<TextField>(_textField(_chunkField)).controller!.text,
      '12',
    );
    expect(
      AsrService.instance.settings.baseUrl,
      oldUrl,
      reason: '保存失败不得提交新 baseUrl',
    );
    expect(AsrService.instance.settings.chunkSeconds, 9);
    expect(AsrService.instance.settings.timeoutMs, 4000);
    expect(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
      oldBytes,
      reason: '原子写失败后旧 JSON 必须原样保留',
    );
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.stopped,
      reason: '保存失败不得触发重连/改健康状态',
    );
    expect(
      tester.widget<FilledButton>(find.byKey(_saveButton)).onPressed,
      isNotNull,
      reason: '_saving 必须复位，允许重试',
    );

    // 删除障碍后重试：_pendingSave 链未被一次失败卡死。
    await tester.runAsync(() => Directory(tmpPath).delete(recursive: true));
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();
    await _settleAsync(
      tester,
      () =>
          AsrService.instance.settings.baseUrl == newUrl &&
          find.text('已保存。').evaluate().isNotEmpty,
      reason: '修复后保存成功',
    );
    final saved = jsonDecode(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
    ) as Map<String, dynamic>;
    expect(saved['baseUrl'], newUrl);
    expect(saved['chunkSeconds'], 12);
    expect(saved['timeoutMs'], 5000);
    expect(AsrService.instance.settings.baseUrl, newUrl);
    expect(
      AsrService.instance.health.value,
      AsrServiceHealth.stopped,
      reason: '未开启 → 保存后仍是 stopped',
    );
    expect(c.asrEnabled, isFalse);
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });

  // ── 数值校验 ──────────────────────────────────────────────────

  testWidgets('分片/超时非法或越界：提示并阻止保存；边界值原样保存', (tester) async {
    final server = (await tester.runAsync(FakeAsrServer.start))!;
    addTearDown(server.close);
    await tester.runAsync(
      () => _writeSettings(
        AsrSettings(
          enabled: false,
          baseUrl: server.baseUrl,
          mode: AsrMode.batch,
          chunkSeconds: 9,
          timeoutMs: 4000,
        ),
      ),
    );
    await _pumpSettings(tester);
    final bytesBefore = (await tester.runAsync(
      () => _settingsFile.readAsString(),
    ))!;
    final requestsBefore = server.requests.length;

    const chunkHint = '批量分块需为 1–60';
    const timeoutHint = '请求超时需为 1000–120000';
    final cases = <(Key, String, String)>[
      (_chunkField, 'abc', chunkHint),
      (_chunkField, '0', chunkHint),
      (_chunkField, '61', chunkHint),
      (_chunkField, '', chunkHint),
      (_timeoutField, 'abc', timeoutHint),
      (_timeoutField, '999', timeoutHint),
      (_timeoutField, '120001', timeoutHint),
      (_timeoutField, '', timeoutHint),
    ];

    for (final (field, value, hint) in cases) {
      // 先把两个字段都归位到合法值，确保本次只触发一个字段的错误。
      await _enterAsr(tester, _chunkField, '9');
      await _enterAsr(tester, _timeoutField, '4000');
      await _enterAsr(tester, field, value);

      await tester.ensureVisible(find.byKey(_saveButton));
      await tester.tap(find.byKey(_saveButton));
      await tester.pump();
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(field),
          matching: find.textContaining(hint),
        ),
        findsOneWidget,
        reason: '字段内 errorText：$field "$value"',
      );
      expect(
        _snackTexts(tester).any((t) => t.contains('未保存：')),
        isTrue,
        reason: '必须弹「未保存：…」而不是静默回落',
      );
      expect(
        _snackTexts(tester).any((t) => t.contains('未保存：$hint')),
        isTrue,
        reason: '提示要包含具体范围（$field "$value"）',
      );
      expect(find.text('已保存。'), findsNothing);
      expect(
        tester.widget<FilledButton>(find.byKey(_saveButton)).onPressed,
        isNotNull,
        reason: '校验失败不算一次保存：按钮保持可点',
      );
      expect(
        (await tester.runAsync(() => _settingsFile.readAsString()))!,
        bytesBefore,
        reason: '非法输入不得改写 asr_settings.json',
      );
      expect(
        server.requests.length,
        requestsBefore,
        reason: '校验在保存链路之前返回：不联网、不写 Key',
      );
    }

    // 合法边界 60 / 120000：原样保存，不被 clamp 改写成别的值。
    await _enterAsr(tester, _chunkField, '60');
    await _enterAsr(tester, _timeoutField, '120000');
    await tester.ensureVisible(find.byKey(_saveButton));
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();
    await _settleAsync(
      tester,
      () =>
          AsrService.instance.settings.chunkSeconds == 60 &&
          AsrService.instance.settings.timeoutMs == 120000 &&
          tester.widget<FilledButton>(find.byKey(_saveButton)).onPressed != null,
      reason: '上边界保存完成',
    );
    var saved = jsonDecode(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
    ) as Map<String, dynamic>;
    expect(saved['chunkSeconds'], 60);
    expect(saved['timeoutMs'], 120000);
    expect(
      tester.widget<TextField>(_textField(_chunkField)).controller!.text,
      '60',
    );
    expect(
      tester.widget<TextField>(_textField(_timeoutField)).controller!.text,
      '120000',
    );

    // 合法下边界 1 / 1000：同样原样保存。
    await _enterAsr(tester, _chunkField, '1');
    await _enterAsr(tester, _timeoutField, '1000');
    await tester.ensureVisible(find.byKey(_saveButton));
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();
    await _settleAsync(
      tester,
      () =>
          AsrService.instance.settings.chunkSeconds == 1 &&
          AsrService.instance.settings.timeoutMs == 1000 &&
          tester.widget<FilledButton>(find.byKey(_saveButton)).onPressed != null,
      reason: '下边界保存完成',
    );
    saved = jsonDecode(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
    ) as Map<String, dynamic>;
    expect(saved['chunkSeconds'], 1);
    expect(saved['timeoutMs'], 1000);
    expect(server.requests.length, requestsBefore, reason: '保存配置本身不探测、不上传');
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载旧配置仍 clamp：0/999999 → 1/120000，保存后写回合法值', (tester) async {
    // 必须绕开 _writeSettings（toJson 会先 clamp），才能种出越界的旧字节。
    await tester.runAsync(
      () => _writeRawSettings(
        '{"baseUrl":"http://127.0.0.1:8390","mode":"batch",'
        '"chunkSeconds":0,"timeoutMs":999999}',
      ),
    );
    await _pumpSettings(tester);

    expect(
      tester.widget<TextField>(_textField(_chunkField)).controller!.text,
      '1',
      reason: 'fromJson 必须把 0 clamp 到 1（旧配置的防线）',
    );
    expect(
      tester.widget<TextField>(_textField(_timeoutField)).controller!.text,
      '120000',
      reason: 'fromJson 必须把 999999 clamp 到 120000',
    );
    expect(AsrService.instance.settings.chunkSeconds, 1);
    expect(AsrService.instance.settings.timeoutMs, 120000);
    expect(
      AsrService.instance.settings.protocol,
      AsrApiProtocol.openAi,
      reason: '旧 JSON 没有 protocol 字段时按 OpenAI 兼容读取',
    );
    expect(AsrService.instance.health.value, AsrServiceHealth.stopped);
    expect(_protocolSelection(tester), {AsrApiProtocol.openAi});
    expect(_modeEditable(tester), isTrue);

    await tester.ensureVisible(find.byKey(_saveButton));
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();
    await _settleAsync(
      tester,
      () => find.text('已保存。').evaluate().isNotEmpty,
      reason: 'clamp 后的合法值保存成功',
    );
    final saved = jsonDecode(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
    ) as Map<String, dynamic>;
    expect(saved['chunkSeconds'], 1);
    expect(saved['timeoutMs'], 120000);
    expect(saved['protocol'], 'openai');
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });

  // ── 协议选择：OpenAI 兼容 / 原生 /inference ─────────────────────────

  testWidgets('协议切换：切到原生 /inference 强制批量并禁用模式，切回 OpenAI 恢复可编辑', (
    tester,
  ) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
      ),
    );
    await _pumpSettings(tester);
    const hint = ValueKey('settings-asr-unsaved-hint');
    const protocolHint = ValueKey('settings-asr-protocol-hint');

    expect(_protocolSelection(tester), {AsrApiProtocol.openAi});
    expect(_modeSelection(tester), {AsrMode.batch});
    expect(_modeEditable(tester), isTrue);
    expect(
      tester
          .widget<SegmentedButton<AsrApiProtocol>>(find.byKey(_protocolField))
          .onSelectionChanged,
      isNotNull,
      reason: '协议选择器必须可由键盘/点击切换',
    );
    expect(find.byKey(protocolHint), findsNothing);
    expect(find.byKey(hint), findsNothing, reason: '初始未修改不显示未保存提示');

    await _tapProtocol(tester, AsrApiProtocol.inference);
    expect(_protocolSelection(tester), {AsrApiProtocol.inference});
    expect(_modeSelection(tester), {AsrMode.batch});
    expect(_modeEditable(tester), isFalse, reason: '原生 /inference 禁用模式选择');
    expect(find.byKey(protocolHint), findsOneWidget);
    expect(find.byKey(hint), findsOneWidget, reason: '修改协议属于未保存更改');

    await _tapProtocol(tester, AsrApiProtocol.openAi);
    expect(_protocolSelection(tester), {AsrApiProtocol.openAi});
    expect(_modeEditable(tester), isTrue, reason: '切回 OpenAI 兼容后模式可编辑');
    expect(find.byKey(protocolHint), findsNothing);
    expect(find.byKey(hint), findsNothing, reason: '协议改回原值后未保存提示消失');
    expect(tester.takeException(), isNull);
  });

  testWidgets('从自动模式切到原生 /inference 会强制改为批量', (tester) async {
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.auto,
      ),
    );
    await _pumpSettings(tester, controller: c);

    expect(_modeSelection(tester), {AsrMode.auto});
    expect(_modeEditable(tester), isTrue);

    await _tapProtocol(tester, AsrApiProtocol.inference);
    expect(_modeSelection(tester), {AsrMode.batch}, reason: '必须强制为批量');
    expect(_modeEditable(tester), isFalse);

    await _tapProtocol(tester, AsrApiProtocol.openAi);
    expect(_modeEditable(tester), isTrue, reason: '切回 OpenAI 兼容后恢复可编辑');
    expect(
      _modeSelection(tester),
      {AsrMode.batch},
      reason: '被强制后的批量模式保留，不再自动回到自动/流式',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载已保存的原生 /inference 配置：协议回填、强制批量并禁用模式', (
    tester,
  ) async {
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.auto,
        protocol: AsrApiProtocol.inference,
      ),
    );
    await _pumpSettings(tester, controller: c);

    expect(_protocolSelection(tester), {AsrApiProtocol.inference});
    expect(_modeSelection(tester), {AsrMode.batch});
    expect(_modeEditable(tester), isFalse);
    expect(
      find.byKey(const ValueKey('settings-asr-protocol-hint')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-unsaved-hint')),
      findsNothing,
      reason: '加载即强制批量，不算未保存更改',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存原生 /inference：落盘 protocol=inference、mode=batch 并清除未保存提示', (
    tester,
  ) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
      ),
    );
    await _pumpSettings(tester);
    const hint = ValueKey('settings-asr-unsaved-hint');

    await _tapProtocol(tester, AsrApiProtocol.inference);
    expect(find.byKey(hint), findsOneWidget);
    await tester.ensureVisible(find.byKey(_saveButton));
    await tester.pump();
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();
    await _settleAsync(
      tester,
      () =>
          AsrService.instance.settings.protocol == AsrApiProtocol.inference &&
          find.text('已保存。').evaluate().isNotEmpty,
      reason: '原生协议保存完成',
    );
    final saved = jsonDecode(
      (await tester.runAsync(() => _settingsFile.readAsString()))!,
    ) as Map<String, dynamic>;
    expect(saved['protocol'], 'inference');
    expect(saved['mode'], 'batch');
    expect(AsrService.instance.settings.protocol, AsrApiProtocol.inference);
    expect(AsrService.instance.settings.mode, AsrMode.batch);
    expect(find.byKey(hint), findsNothing, reason: '保存成功后未保存提示消失');
    expect(_modeEditable(tester), isFalse, reason: '保存后仍锁定批量模式');
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('发送测试音频透传当前协议：默认 OpenAI 兼容，切到原生后传 inference', (
    tester,
  ) async {
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      ),
      testResult: const AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.success,
        message: '测试音频转写成功',
        text: '完成',
      ),
    );
    await _pumpSettings(tester, controller: c);
    const testButton = ValueKey('settings-asr-test');

    await tester.ensureVisible(find.byKey(testButton));
    await tester.pump();
    await tester.tap(find.byKey(testButton));
    await tester.pump();
    expect(c.testCalls, 1);
    expect(c.lastTestProtocol, AsrApiProtocol.openAi);

    await _tapProtocol(tester, AsrApiProtocol.inference);
    await tester.ensureVisible(find.byKey(testButton));
    await tester.pump();
    await tester.tap(find.byKey(testButton));
    await tester.pump();
    expect(c.testCalls, 2);
    expect(c.lastTestProtocol, AsrApiProtocol.inference);
    expect(tester.takeException(), isNull);
  });

  testWidgets('520 窄窗与 2.0×：协议/模式选择器在内容列内且不溢出', (tester) async {
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      ),
    );
    await _pumpSettings(
      tester,
      size: const Size(520, 1800),
      textScale: 2,
      controller: c,
    );
    await _scrollToAsrForm(tester);

    final groupWidth = tester.getSize(find.byKey(_asrGroup)).width;
    final protocolFinder = find.byKey(_protocolField);
    final modeFinder = find.byKey(_modeField);
    expect(protocolFinder, findsOneWidget);
    expect(modeFinder, findsOneWidget);
    expect(tester.getSize(protocolFinder).width, lessThanOrEqualTo(groupWidth + 0.5));
    expect(tester.getSize(modeFinder).width, lessThanOrEqualTo(groupWidth + 0.5));
    expect(tester.takeException(), isNull);

    await _tapProtocol(tester, AsrApiProtocol.inference);
    expect(
      find.byKey(const ValueKey('settings-asr-protocol-hint')),
      findsOneWidget,
    );
    expect(tester.getSize(protocolFinder).width, lessThanOrEqualTo(groupWidth + 0.5));
    expect(tester.getSize(modeFinder).width, lessThanOrEqualTo(groupWidth + 0.5));
    expect(tester.takeException(), isNull);
  });

  // ── API Key 显隐、未保存更改提示与字段圆角 ───────────────────────────

  testWidgets('API Key 默认隐藏，显隐按钮切换 Tooltip 且不清空内容、不改清除标记', (
    tester,
  ) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
        ),
      ),
    );
    await _pumpSettings(tester);

    const visibility = ValueKey('settings-asr-api-key-visibility');
    const hint = ValueKey('settings-asr-unsaved-hint');
    const clearButton = ValueKey('settings-asr-clear-key');
    const pending = ValueKey('settings-asr-clear-key-pending');

    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isTrue,
      reason: 'API Key 默认遮挡',
    );
    expect(find.byKey(visibility), findsOneWidget);
    expect(find.byTooltip('显示 API Key'), findsOneWidget);
    expect(find.byKey(hint), findsNothing, reason: '初始未修改不显示未保存提示');
    expect(find.byKey(clearButton), findsOneWidget);

    final initialHeight = tester.getSize(find.byKey(_apiKeyField)).height;

    // 只看显隐不是修改：内容、清除标记与未保存提示都保持原样。
    await tester.ensureVisible(find.byKey(visibility));
    await tester.pump();
    await tester.tap(find.byKey(visibility));
    await tester.pump();
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isFalse,
    );
    expect(find.byTooltip('隐藏 API Key'), findsOneWidget);
    expect(find.byKey(hint), findsNothing);
    expect(find.byKey(clearButton), findsOneWidget);
    expect(find.byKey(pending), findsNothing);
    expect(
      tester.getSize(find.byKey(_apiKeyField)).height,
      closeTo(initialHeight, 0.01),
      reason: '显隐切换不改变字段高度',
    );

    await tester.tap(find.byKey(visibility));
    await tester.pump();
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isTrue,
    );
    expect(find.byTooltip('显示 API Key'), findsOneWidget);
    expect(find.byKey(hint), findsNothing);

    // 输入内容后切换显隐：文本不会被清空。
    await _enterAsr(tester, _apiKeyField, 'sk-secret-value');
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).controller!.text,
      'sk-secret-value',
    );
    expect(find.byKey(hint), findsOneWidget, reason: '输入新 Key 属于未保存修改');
    await tester.tap(find.byKey(visibility));
    await tester.pump();
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).controller!.text,
      'sk-secret-value',
      reason: '切换显隐不得清空输入',
    );
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isFalse,
    );
    await _enterAsr(tester, _apiKeyField, '');

    // 待清除标记存在时切换显隐：标记不被撤销。
    await tester.tap(find.byKey(clearButton));
    await tester.pump();
    expect(find.byKey(pending), findsOneWidget);
    expect(find.byKey(hint), findsOneWidget, reason: '标记清除属于未保存修改');
    await tester.tap(find.byKey(visibility));
    await tester.pump();
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isTrue,
    );
    expect(find.byKey(pending), findsOneWidget);
    expect(find.byKey(clearButton), findsNothing);
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).controller!.text,
      isEmpty,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('未保存提示：初始无，改任一字段出现且非模态，改回原值消失', (
    tester,
  ) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8391',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
          model: 'baseline-model',
          language: 'zh',
          mode: AsrMode.batch,
          chunkSeconds: 10,
          timeoutMs: 5000,
        ),
      ),
    );
    await _pumpSettings(tester);

    const hint = ValueKey('settings-asr-unsaved-hint');
    Finder hintFinder() => find.byKey(hint);
    void expectHint(bool visible, String reason) {
      expect(hintFinder(), visible ? findsOneWidget : findsNothing, reason: reason);
      expect(find.byType(AlertDialog), findsNothing, reason: '未保存提示不得弹模态框');
    }
    void expectHintCopy() {
      expect(
        find.descendant(
          of: hintFinder(),
          matching: find.textContaining('有未保存的更改'),
        ),
        findsOneWidget,
      );
    }

    expectHint(false, '加载完成后未修改不显示');

    // 服务地址
    await _enterAsr(tester, _urlField, 'http://127.0.0.1:8392');
    expectHint(true, '修改地址后出现');
    expectHintCopy();
    await _enterAsr(tester, _urlField, 'http://127.0.0.1:8391');
    expectHint(false, '改回地址后消失');

    // 模型
    await _enterAsr(tester, const ValueKey('settings-asr-model'), 'other-model');
    expectHint(true, '修改模型后出现');
    await _enterAsr(tester, const ValueKey('settings-asr-model'), 'baseline-model');
    expectHint(false, '改回模型后消失');

    // 语言
    await _enterAsr(tester, const ValueKey('settings-asr-language'), 'en');
    expectHint(true, '修改语言后出现');
    await _enterAsr(tester, const ValueKey('settings-asr-language'), 'zh');
    expectHint(false, '改回语言后消失');

    // 模式
    final modeFinder = find.byKey(_modeField);
    await tester.tap(
      find.descendant(of: modeFinder, matching: find.text('自动')),
    );
    await tester.pump();
    expectHint(true, '修改模式后出现');
    await tester.tap(
      find.descendant(of: modeFinder, matching: find.text('批量')),
    );
    await tester.pump();
    expectHint(false, '改回模式后消失');

    // 协议
    await _tapProtocol(tester, AsrApiProtocol.inference);
    expectHint(true, '修改协议后出现');
    await _tapProtocol(tester, AsrApiProtocol.openAi);
    expectHint(false, '改回协议后消失');

    // 分块
    await _enterAsr(tester, _chunkField, '12');
    expectHint(true, '修改分块后出现');
    await _enterAsr(tester, _chunkField, '10');
    expectHint(false, '改回分块后消失');

    // 超时
    await _enterAsr(tester, _timeoutField, '6000');
    expectHint(true, '修改超时后出现');
    await _enterAsr(tester, _timeoutField, '5000');
    expectHint(false, '改回超时后消失');

    // 预设
    await tester.ensureVisible(
      find.byKey(const ValueKey('settings-asr-preset-local')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('settings-asr-preset-local')));
    await tester.pump();
    expectHint(true, '选择预设后出现');
    await _enterAsr(tester, _urlField, 'http://127.0.0.1:8391');
    await _enterAsr(tester, const ValueKey('settings-asr-model'), 'baseline-model');
    await tester.tap(
      find.descendant(of: modeFinder, matching: find.text('批量')),
    );
    await tester.pump();
    expectHint(false, '手动恢复预设改动后消失');

    // API Key 文本
    await _enterAsr(tester, _apiKeyField, 'sk-new');
    expectHint(true, '输入 API Key 后出现');
    await _enterAsr(tester, _apiKeyField, '');
    expectHint(false, '清空 API Key 输入后消失');

    // 清除标记
    const clearButton = ValueKey('settings-asr-clear-key');
    const cancelClear = ValueKey('settings-asr-clear-key-cancel');
    await tester.ensureVisible(find.byKey(clearButton));
    await tester.pump();
    await tester.tap(find.byKey(clearButton));
    await tester.pump();
    expectHint(true, '标记清除 API Key 后出现');
    await tester.tap(find.byKey(cancelClear));
    await tester.pump();
    expectHint(false, '取消清除标记后消失');
    expect(tester.takeException(), isNull);
  });

  testWidgets('未保存提示：保存成功后消失，保存失败时保留', (tester) async {
    final server = (await tester.runAsync(FakeAsrServer.start))!;
    addTearDown(server.close);
    const oldUrl = 'http://127.0.0.1:8391';
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: oldUrl,
          mode: AsrMode.batch,
          chunkSeconds: 9,
          timeoutMs: 4000,
        ),
      ),
    );
    await _pumpSettings(tester);
    const hint = ValueKey('settings-asr-unsaved-hint');
    expect(find.byKey(hint), findsNothing);

    try {
      // 先制造保存失败：提示必须保留，字段保留用户输入。
      await _enterAsr(tester, _urlField, server.baseUrl);
      await tester.pump();
      expect(find.byKey(hint), findsOneWidget);
      final tmpPath = '${_settingsFile.path}.tmp';
      await tester.runAsync(() => Directory(tmpPath).create(recursive: true));
      addTearDown(() async {
        final dir = Directory(tmpPath);
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      await tester.ensureVisible(find.byKey(_saveButton));
      await tester.tap(find.byKey(_saveButton));
      await tester.pump();
      await _settleAsync(
        tester,
        () => _snackTexts(tester).any((t) => t.contains('配置保存失败')),
        reason: '保存失败提示出现',
      );
      await tester.pump();
      expect(
        find.byKey(hint),
        findsOneWidget,
        reason: '保存失败后未保存提示必须保留',
      );
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        tester.widget<TextField>(_textField(_urlField)).controller!.text,
        server.baseUrl,
        reason: '保存失败保留用户输入',
      );

      // 移除故障后重试：保存成功，提示消失。
      await tester.runAsync(() => Directory(tmpPath).delete(recursive: true));
      await tester.tap(find.byKey(_saveButton));
      await tester.pump();
      await _settleAsync(
        tester,
        () =>
            AsrService.instance.settings.baseUrl == server.baseUrl &&
            find.text('已保存。').evaluate().isNotEmpty &&
            tester.widget<FilledButton>(find.byKey(_saveButton)).onPressed !=
                null,
        reason: '修复后保存成功',
      );
      await tester.pump();
      expect(
        find.byKey(hint),
        findsNothing,
        reason: '保存成功后未保存提示消失',
      );
      expect(tester.takeException(), isNull);
    } finally {
      await _settleAndReanchorSaves(tester);
    }
  });

  testWidgets('所有 ASR 输入框边框圆角统一为 6 pt', (tester) async {
    await _pumpSettings(tester);

    for (final key in const [
      _urlField,
      _apiKeyField,
      ValueKey('settings-asr-model'),
      ValueKey('settings-asr-language'),
      _chunkField,
      _timeoutField,
    ]) {
      final field = tester.widget<TextField>(_textField(key));
      final border = field.decoration?.border;
      expect(border, isA<OutlineInputBorder>(), reason: '$key outline border');
      expect(
        (border as OutlineInputBorder).borderRadius,
        AppRadius.controlBorder,
        reason: '$key border radius must be AppRadius.controlBorder (6 pt)',
      );
    }
    expect(tester.takeException(), isNull);
  });

  // ── 表单间距与保存指示器 ─────────────────────────────────────────────

  testWidgets('API Key 与模型/语言之间留 12 pt', (tester) async {
    await _pumpSettings(tester);

    final apiKey = find.byKey(_apiKeyField);
    final model = find.byKey(const ValueKey('settings-asr-model'));
    expect(apiKey, findsOneWidget);
    expect(model, findsOneWidget);
    expect(
      tester.getTopLeft(model).dy - tester.getBottomLeft(apiKey).dy,
      closeTo(AppSpacing.md, 0.5),
      reason: '两个输入行不能只隔 4 pt',
    );
    // 模型与语言仍然同一行、间隔 8 pt。
    final language = find.byKey(const ValueKey('settings-asr-language'));
    expect(
      tester.getTopLeft(language).dy,
      closeTo(tester.getTopLeft(model).dy, 0.5),
    );
    expect(
      tester.getTopLeft(language).dx - tester.getTopRight(model).dx,
      closeTo(AppSpacing.sm, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('换行按钮组与「重新检查服务」提示都有明确间距', (tester) async {
    await tester.runAsync(
      () => _writeSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
      ),
    );
    await _pumpSettings(tester, size: const Size(720, 4000));

    // 预设按钮组换行时上下不粘连。
    final preset = find.byKey(const ValueKey('settings-asr-preset-groq'));
    expect(preset, findsOneWidget);
    final presetWrap = tester.widget<Wrap>(
      find.ancestor(of: preset, matching: find.byType(Wrap)).first,
    );
    expect(presetWrap.runSpacing, AppSpacing.sm);

    // 底部动作组（发送测试音频 / 保存）同样声明换行间距。
    final save = find.byKey(_saveButton);
    expect(save, findsOneWidget);
    final actionWrap = tester.widget<Wrap>(
      find.ancestor(of: save, matching: find.byType(Wrap)).first,
    );
    expect(actionWrap.runSpacing, AppSpacing.sm);

    // 「重新检查服务」与下面的解释文字至少留 4 pt。
    final recheck = find.byKey(_recheckButton);
    final hint = find.byKey(const ValueKey('settings-asr-recheck-hint'));
    expect(recheck, findsOneWidget);
    expect(hint, findsOneWidget);
    expect(
      tester.getTopLeft(hint).dy - tester.getBottomLeft(recheck).dy,
      greaterThanOrEqualTo(AppSpacing.xs),
      reason: '按钮与说明不能贴在一起',
    );
    expect(
      tester.getTopLeft(hint).dy - tester.getBottomLeft(recheck).dy,
      lessThanOrEqualTo(AppSpacing.sm),
    );

    // 诊断区「桥接日志」的两个动作也是换行按钮组，同样声明换行间距。
    final bridgeCopy = find.byKey(
      const ValueKey('settings-bridge-log-copy'),
    );
    expect(bridgeCopy, findsOneWidget);
    final bridgeWrap = tester.widget<Wrap>(
      find.ancestor(of: bridgeCopy, matching: find.byType(Wrap)).first,
    );
    expect(bridgeWrap.runSpacing, AppSpacing.sm);

    expect(tester.takeException(), isNull);
  });

  testWidgets('保存中的指示器使用按钮前景色，而不是同色叠在同色上', (tester) async {
    final c = _PendingSaveController();
    await _pumpSettings(tester, controller: c);

    final save = find.byKey(_saveButton);
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();

    expect(c.saveCalls, 1);
    final spinnerFinder = find.descendant(
      of: save,
      matching: find.byType(CircularProgressIndicator),
    );
    expect(spinnerFinder, findsOneWidget);
    final scheme = Theme.of(tester.element(save)).colorScheme;
    expect(
      tester.widget<CircularProgressIndicator>(spinnerFinder).color,
      scheme.onPrimary,
      reason: '青色填充按钮上的加载圈必须用高对比度前景色',
    );
    // 保存中按钮保持禁用，避免重复提交。
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存中的指示器在减弱动态效果时不再排帧', (tester) async {
    final c = _PendingSaveController();
    await _pumpSettings(tester, controller: c, disableAnimations: true);

    final save = find.byKey(_saveButton);
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 100));

    expect(c.saveCalls, 1);
    final spinner = find.descendant(
      of: save,
      matching: find.byType(CircularProgressIndicator),
    );
    expect(spinner, findsOneWidget);
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '减弱动态效果时保存指示器不得持续驱动帧调度',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存中的指示器在正常动态效果下继续排帧', (tester) async {
    final c = _PendingSaveController();
    await _pumpSettings(tester, controller: c);

    final save = find.byKey(_saveButton);
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 100));

    expect(c.saveCalls, 1);
    final spinner = find.descendant(
      of: save,
      matching: find.byType(CircularProgressIndicator),
    );
    expect(spinner, findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重新检查中的指示器在减弱动态效果时不再排帧', (tester) async {
    final gate = Completer<void>();
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      ),
      probeGate: gate,
    );
    await _pumpSettings(tester, controller: c, disableAnimations: true);

    final recheck = find.byKey(_recheckButton);
    expect(recheck, findsOneWidget);
    await tester.ensureVisible(recheck);
    await tester.pump();
    await tester.tap(recheck);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 100));

    expect(c.probeCalls, 1);
    expect(find.text('正在检查…'), findsOneWidget);
    final spinner = find.descendant(
      of: recheck,
      matching: find.byType(CircularProgressIndicator),
    );
    expect(spinner, findsOneWidget);
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '减弱动态效果时重新检查指示器不得持续驱动帧调度',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('重新检查中的指示器在正常动态效果下继续排帧', (tester) async {
    final gate = Completer<void>();
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      ),
      probeGate: gate,
    );
    await _pumpSettings(tester, controller: c);

    final recheck = find.byKey(_recheckButton);
    expect(recheck, findsOneWidget);
    await tester.ensureVisible(recheck);
    await tester.pump();
    await tester.tap(recheck);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 100));

    expect(c.probeCalls, 1);
    expect(find.text('正在检查…'), findsOneWidget);
    final spinner = find.descendant(
      of: recheck,
      matching: find.byType(CircularProgressIndicator),
    );
    expect(spinner, findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('1.3x text scale stacks the ASR field pairs vertically', (
    tester,
  ) async {
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      ),
    );
    await _pumpSettings(
      tester,
      size: const Size(320, 740),
      textScale: 1.3,
      controller: c,
    );
    await _scrollToAsrForm(tester);

    final model = find.byKey(const ValueKey('settings-asr-model'));
    final language = find.byKey(const ValueKey('settings-asr-language'));
    final chunk = find.byKey(_chunkField);
    final timeout = find.byKey(_timeoutField);
    expect(
      tester.getTopLeft(language).dy,
      greaterThan(tester.getTopLeft(model).dy),
      reason: '恰好 1.3× 时模型与语言即应纵向堆叠',
    );
    expect(
      tester.getTopLeft(timeout).dy,
      greaterThan(tester.getTopLeft(chunk).dy),
      reason: '恰好 1.3× 时分块与超时即应纵向堆叠',
    );
    final groupWidth = tester.getSize(find.byKey(_asrGroup)).width;
    for (final field in [model, language, chunk, timeout]) {
      expect(tester.getSize(field).width, closeTo(groupWidth, 0.5));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '320x740 at 2x stacks ASR field pairs and keeps every label untruncated',
    (tester) async {
      final c = _AsrTestController(
        settings: const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
      );
      await _pumpSettings(
        tester,
        size: const Size(320, 740),
        textScale: 2,
        controller: c,
      );
      await _scrollToAsrForm(tester);

      for (final (key, label) in const [
        (_urlField, '服务地址'),
        (_apiKeyField, 'API Key'),
        (ValueKey('settings-asr-model'), '模型'),
        (ValueKey('settings-asr-language'), '语言'),
        (_chunkField, '批量分块（秒）'),
        (_timeoutField, '请求超时（毫秒）'),
      ]) {
        final labelFinder = find.descendant(
          of: find.byKey(key),
          matching: find.text(label),
        );
        expect(labelFinder, findsOneWidget, reason: '$label 标签必须存在');
        final paragraph = tester.renderObject<RenderParagraph>(labelFinder);
        expect(
          _labelIsTruncated(paragraph),
          isFalse,
          reason: '$label 标签不得在 320 px / 2× 下被截断',
        );
      }

      final groupWidth = tester.getSize(find.byKey(_asrGroup)).width;
      final model = find.byKey(const ValueKey('settings-asr-model'));
      final language = find.byKey(const ValueKey('settings-asr-language'));
      final chunk = find.byKey(_chunkField);
      final timeout = find.byKey(_timeoutField);
      for (final field in [
        find.byKey(_urlField),
        find.byKey(_apiKeyField),
        model,
        language,
        chunk,
        timeout,
      ]) {
        expect(field, findsOneWidget);
        expect(tester.getSize(field).width, closeTo(groupWidth, 0.5));
      }
      expect(
        tester.getTopLeft(language).dy,
        greaterThan(tester.getTopLeft(model).dy),
        reason: '模型与语言在 2× 下必须纵向堆叠',
      );
      expect(
        tester.getTopLeft(language).dy,
        closeTo(tester.getBottomLeft(model).dy + AppSpacing.sm, 0.5),
      );
      expect(
        tester.getTopLeft(language).dx,
        closeTo(tester.getTopLeft(model).dx, 0.5),
      );
      expect(
        tester.getTopLeft(timeout).dy,
        greaterThan(tester.getTopLeft(chunk).dy),
        reason: '分块与超时在 2× 下必须纵向堆叠',
      );
      expect(
        tester.getTopLeft(timeout).dy,
        closeTo(tester.getBottomLeft(chunk).dy + AppSpacing.sm, 0.5),
      );
      expect(
        tester.getTopLeft(timeout).dx,
        closeTo(tester.getTopLeft(chunk).dx, 0.5),
      );

      final save = find.byKey(_saveButton);
      await tester.ensureVisible(save);
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(c.saveCalls, 1);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(2),
            ),
            child: child!,
          ),
          home: const Scaffold(
            body: Center(
              child: SizedBox(
                width: 40,
                child: Text(
                  '请求超时（毫秒）',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final negative = tester.renderObject<RenderParagraph>(
        find.text('请求超时（毫秒）'),
      );
      expect(
        _labelIsTruncated(negative),
        isTrue,
        reason: '负向对照：同一测量 helper 必须能识别被 40 pt 宽度截断的标签',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a long ASR test result scrolls inside a bounded 160 pt viewport',
    (tester) async {
      const longText =
          '这是一次很长的测试音频转写结果，用来确认面板不会在第四行之后直接裁掉后续文字。\n'
          '第二段继续补充：麦克风、实时转写与录音保留各自独立工作，服务不可达时录音不受影响。\n'
          '第三段继续补充：如果结果很长，应当可以在面板内部滚动查看全部文字，而不是静默丢弃后半段。\n'
          '最后一段：测试音频上传成功，返回文字完整可读。';
      final c = _AsrTestController(
        settings: const AsrSettings(
          enabled: false,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
        testResult: const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.success,
          message: '测试音频转写成功',
          text: longText,
        ),
      );
      await _pumpSettings(
        tester,
        size: const Size(320, 740),
        textScale: 2,
        controller: c,
      );
      await _scrollToAsrForm(tester);

      final testButton = find.byKey(const ValueKey('settings-asr-test'));
      await tester.ensureVisible(testButton);
      await tester.pump();
      await tester.tap(testButton);
      await tester.pump();
      await tester.pump();
      expect(c.testCalls, 1);

      final panel = find.byKey(const ValueKey('settings-asr-test-result'));
      expect(panel, findsOneWidget);
      await tester.ensureVisible(panel);
      await tester.pump();

      final selectable = find.descendant(
        of: panel,
        matching: find.byType(SelectableText),
      );
      expect(selectable, findsOneWidget);
      expect(tester.widget<SelectableText>(selectable).data, longText);
      expect(
        tester.widget<SelectableText>(selectable).maxLines,
        isNull,
        reason: '实测结果不得再用 maxLines: 4 裁掉后续文字',
      );

      final scroll = find.byKey(
        const ValueKey('settings-asr-test-result-scroll'),
      );
      expect(scroll, findsOneWidget);
      final viewportHeight = tester.getSize(scroll).height;
      expect(viewportHeight, lessThanOrEqualTo(AppLayout.resultScrollMaxHeight + 0.5));
      final explanation = find.text(
        '只证明服务接受上传并返回了响应；流式模式仍需真实录音验证。',
      );
      expect(explanation, findsOneWidget);
      final explanationHeight = tester.getSize(explanation).height;
      final panelHeight = tester.getSize(panel).height;
      expect(
        panelHeight,
        closeTo(viewportHeight + AppSpacing.xxs + explanationHeight, 0.5),
        reason: '外层高度应为滚动视口 + 间距 + 固定说明文字，不能把说明文字挤进 160 pt 上限',
      );
      expect(
        panelHeight,
        lessThanOrEqualTo(
          AppLayout.resultScrollMaxHeight +
              AppSpacing.xxs +
              explanationHeight +
              0.5,
        ),
      );

      final innerScroll = find.descendant(
        of: scroll,
        matching: find.byType(SingleChildScrollView),
      );
      expect(innerScroll, findsOneWidget);
      final scrollable = find
          .descendant(
            of: innerScroll,
            matching: find.byType(Scrollable),
          )
          .first;
      final state = tester.state<ScrollableState>(scrollable);
      expect(state.position.maxScrollExtent, greaterThan(0));
      await tester.drag(innerScroll, const Offset(0, -400));
      await tester.pump();
      expect(state.position.pixels, greaterThan(0));
      await tester.drag(innerScroll, const Offset(0, -4000));
      await tester.pump();
      expect(state.position.pixels, closeTo(state.position.maxScrollExtent, 0.5));
      final textRect = tester.getRect(selectable);
      final viewportRect = tester.getRect(scroll);
      expect(textRect.bottom, lessThanOrEqualTo(viewportRect.bottom + 0.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a short ASR test result does not stretch to 160 pt', (
    tester,
  ) async {
    final c = _AsrTestController(
      settings: const AsrSettings(
        enabled: false,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      ),
      testResult: const AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.success,
        message: '测试音频转写成功',
        text: '短文本转写成功。',
      ),
    );
    await _pumpSettings(
      tester,
      size: const Size(320, 740),
      textScale: 2,
      controller: c,
    );
    await _scrollToAsrForm(tester);

    final testButton = find.byKey(const ValueKey('settings-asr-test'));
    await tester.ensureVisible(testButton);
    await tester.pump();
    await tester.tap(testButton);
    await tester.pump();
    await tester.pump();

    final panel = find.byKey(const ValueKey('settings-asr-test-result'));
    expect(panel, findsOneWidget);
    await tester.ensureVisible(panel);
    await tester.pump();
    final selectable = find.descendant(
      of: panel,
      matching: find.byType(SelectableText),
    );
    expect(selectable, findsOneWidget);
    expect(tester.widget<SelectableText>(selectable).maxLines, isNull);
    final scroll = find.byKey(
      const ValueKey('settings-asr-test-result-scroll'),
    );
    expect(scroll, findsOneWidget);
    final viewportHeight = tester.getSize(scroll).height;
    expect(
      viewportHeight,
      lessThan(AppLayout.resultScrollMaxHeight - 0.5),
      reason: '短结果不应被强行撑到 160 pt',
    );
    final explanation = find.text(
      '只证明服务接受上传并返回了响应；流式模式仍需真实录音验证。',
    );
    final explanationHeight = tester.getSize(explanation).height;
    expect(
      tester.getSize(panel).height,
      closeTo(viewportHeight + AppSpacing.xxs + explanationHeight, 0.5),
    );
    final scrollable = find
        .descendant(
          of: scroll,
          matching: find.byType(Scrollable),
        )
        .first;
    expect(
      tester.state<ScrollableState>(scrollable).position.maxScrollExtent,
      0,
    );
    expect(tester.takeException(), isNull);
  });
}

/// 保存调用一直挂起，用来观察「保存中」的按钮与指示器；不写盘、不碰 Keychain。
class _PendingSaveController extends RecorderController {
  _PendingSaveController() : super(loadPersistedState: false);

  final Completer<AsrSettingsApplyResult> gate =
      Completer<AsrSettingsApplyResult>();
  int saveCalls = 0;

  @override
  Future<AsrSettings> loadAsrSettings() async => const AsrSettings();

  @override
  Future<AsrSettingsApplyResult> saveAsrSettings(
    AsrSettings settings, {
    String? apiKey,
    bool clearKey = false,
  }) {
    saveCalls++;
    return gate.future;
  }
}

/// 可配置的假控制器：直接返回本地 ASR 配置，并按需挂起探测/实测调用。
class _AsrTestController extends RecorderController {
  _AsrTestController({
    this.settings = const AsrSettings(),
    this.testResult,
    this.probeGate,
  }) : super(loadPersistedState: false);

  final AsrSettings settings;
  final AsrTranscriptionTestResult? testResult;
  final Completer<void>? probeGate;
  int saveCalls = 0;
  int probeCalls = 0;
  int testCalls = 0;
  AsrApiProtocol? lastTestProtocol;

  @override
  Future<AsrSettings> loadAsrSettings() async => settings;

  @override
  Future<AsrSettingsApplyResult> saveAsrSettings(
    AsrSettings settings, {
    String? apiKey,
    bool clearKey = false,
  }) async {
    saveCalls++;
    return AsrSettingsApplyResult(
      ok: true,
      message: 'ASR 配置已保存',
      settings: settings,
    );
  }

  @override
  Future<void> probeAsrEnvironment() async {
    probeCalls++;
    final gate = probeGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) async {
    testCalls++;
    lastTestProtocol = profile.provider == AsrProviderIds.inference
        ? AsrApiProtocol.inference
        : AsrApiProtocol.openAi;
    return testResult ??
        const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.invalidUrl,
          message: '未配置测试结果',
        );
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrTranscription({
    required String baseUrl,
    required String model,
    required String language,
    required int timeoutMs,
    String? apiKey,
    AsrApiProtocol protocol = AsrApiProtocol.openAi,
  }) async {
    testCalls++;
    lastTestProtocol = protocol;
    return testResult ??
        const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.invalidUrl,
          message: '未配置测试结果',
        );
  }
}

/// Scrolls the settings list until the lazily-built ASR group is mounted and
/// its form has finished loading.
Future<void> _scrollToAsrForm(WidgetTester tester) async {
  await tester.scrollUntilVisible(
    find.byKey(_asrGroup),
    400,
    scrollable: find.byType(Scrollable).first,
    maxScrolls: 80,
  );
  await tester.pump();
  await _settleAsync(
    tester,
    () =>
        find.text('正在读取服务配置…').evaluate().isEmpty &&
        find.byKey(_timeoutField).evaluate().isNotEmpty,
    reason: 'ASR 表单加载完成',
  );
  await tester.pump();
}

bool _labelIsTruncated(RenderParagraph paragraph) {
  final intrinsic = TextPainter(
    text: paragraph.text,
    textDirection: paragraph.textDirection,
    textScaler: paragraph.textScaler,
  )..layout();
  final fullWidth = intrinsic.width;
  intrinsic.dispose();
  final wrapped = TextPainter(
    text: paragraph.text,
    textDirection: paragraph.textDirection,
    textScaler: paragraph.textScaler,
  )..layout(maxWidth: paragraph.size.width);
  final lines = wrapped.computeLineMetrics();
  wrapped.dispose();
  return paragraph.didExceedMaxLines ||
      paragraph.size.width < fullWidth - 0.5 ||
      lines.length > 1;
}

// ── 脚手架 ──────────────────────────────────────────────────────────────

Future<void> _writeSettings(AsrSettings settings) async {
  await _settingsFile.parent.create(recursive: true);
  await _clearProfileDocument();
  await _settingsFile.writeAsString(jsonEncode(settings.toJson()));
}

/// Writes the raw bytes, bypassing [AsrSettings.toJson] clamping. Needed to
/// prove [AsrSettings.fromJson] still clamps an old/hand-edited file.
Future<void> _writeRawSettings(String raw) async {
  await _settingsFile.parent.create(recursive: true);
  await _clearProfileDocument();
  await _settingsFile.writeAsString(raw);
}

/// Legacy fixture writers model a pre-migration install: the schema-2
/// document must be absent so `AsrProfileStore.load()` migrates the written
/// `asr_settings.json` once instead of honoring a previous test's profile.
Future<void> _clearProfileDocument() async {
  for (final name in <String>[
    'asr_profiles.json',
    'asr_profiles.json.tmp',
    'asr_profiles.json.corrupt',
    'asr_secret_save.json',
  ]) {
    final entity = File('${_settingsFile.parent.path}/$name');
    if (await entity.exists()) {
      await entity.delete();
    }
  }
}

/// Enters text into an ASR field, scrolling it into view first.
Future<void> _enterAsr(WidgetTester tester, Key key, String text) async {
  final field = _textField(key);
  await tester.ensureVisible(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
}

Finder _recheckButtonFinder() => find.byKey(_recheckButton);

TextButton _recheckWidget(WidgetTester tester) =>
    tester.widget<TextButton>(_recheckButtonFinder());

/// Text payloads of every mounted SnackBar. Old and new snack bars can coexist
/// for a few frames while the previous one animates out, so callers use
/// `any(...)` instead of assuming exactly one.
List<String> _snackTexts(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)),
    )
    .map((text) => text.data ?? '')
    .toList();

Future<RecorderController> _pumpSettings(
  WidgetTester tester, {
  Size size = const Size(720, 3200),
  double textScale = 1,
  bool disableAnimations = false,
  RecorderController? controller,
}) async {
  final c = controller ?? RecorderController(loadPersistedState: false);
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
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        // 每次挂载都用新 key：同一用例内二次进入设置页必须重新 _load()。
        home: SettingsScreen(key: UniqueKey()),
      ),
    ),
  );
  // _AsrSection._load() 是真实文件读取：FakeAsync 下要 runAsync + pump 才能推进。
  await _settleAsync(
    tester,
    () => find.text('正在读取服务配置…').evaluate().isEmpty,
    reason: '设置页读完 asr_settings.json',
  );
  await tester.pump();
  return c;
}

/// 条件等待 + 真实事件循环让步（widget 测试的 FakeAsync 需要 runAsync 才能
/// 让真实文件/网络 I/O 完成）。没有固定 sleep：每轮只让出 2 ms。
Future<void> _settleAsync(
  WidgetTester tester,
  bool Function() done, {
  String? reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
}

/// Settles the process-global `AsrSettingsStore` save chain, then hands it back
/// to the *root* zone so later widget tests can keep saving.
///
/// Why this is needed: `_Future` schedules a listener added after completion
/// in the zone where the future was **created** (`_zone._scheduleMicrotaskZoned`
/// in `future_impl.dart`). A save triggered by the settings page starts inside
/// that test's FakeAsync zone, so the static `_pendingSave` ends up owned by a
/// zone that stops being pumped when the test ends. The next test's
/// `saveSettings()` would then wait forever on a dead microtask queue. The
/// store exposes no reset seam, so we append one no-op save from `Zone.root`:
/// its listeners are scheduled on the real event loop, leaving `_pendingSave`
/// rooted outside FakeAsync for the rest of the file.
Future<void> _settleAndReanchorSaves(WidgetTester tester) async {
  final pending = AsrSettingsStore.debugDrainPendingWrites();
  var settled = false;
  unawaited(pending.whenComplete(() => settled = true));
  await _settleAsync(
    tester,
    () => settled,
    timeout: const Duration(seconds: 3),
    reason: 'settings save chain settled',
  );

  // Root-zone save: rewrites the test's settings file with defaults, so call
  // this only after the test's own assertions. Its value is the zone binding.
  late Future<void> anchored;
  Zone.root.run(() {
    anchored = AsrSettingsStore.saveSettings(const AsrSettings());
  });
  var anchoredSettled = false;
  unawaited(anchored.whenComplete(() => anchoredSettled = true));
  await _settleAsync(
    tester,
    () => anchoredSettled,
    timeout: const Duration(seconds: 3),
    reason: 'settings save chain re-anchored to the root zone',
  );
}

Finder _asrSwitch() =>
    find.descendant(of: find.byKey(_asrGroup), matching: find.byType(Switch));

Set<AsrApiProtocol> _protocolSelection(WidgetTester tester) => tester
    .widget<SegmentedButton<AsrApiProtocol>>(find.byKey(_protocolField))
    .selected;

Set<AsrMode> _modeSelection(WidgetTester tester) =>
    tester.widget<SegmentedButton<AsrMode>>(find.byKey(_modeField)).selected;

bool _modeEditable(WidgetTester tester) =>
    tester
        .widget<SegmentedButton<AsrMode>>(find.byKey(_modeField))
        .onSelectionChanged !=
    null;

Future<void> _tapProtocol(WidgetTester tester, AsrApiProtocol protocol) async {
  final selector = find.byKey(_protocolField);
  await tester.ensureVisible(selector);
  await tester.pump();
  await tester.tap(
    find.descendant(of: selector, matching: find.text(protocol.label)),
  );
  await tester.pump();
  // Switching protocols toggles the privacy card above the form; re-anchor
  // so callers can still find the control at large text scales.
  final attached = find.byKey(_protocolField, skipOffstage: false);
  if (attached.evaluate().isNotEmpty) {
    await tester.ensureVisible(attached);
    await tester.pump();
  }
}

Finder _textField(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

Finder _textInside(String text) => find.descendant(
  of: find.byKey(_asrGroup),
  matching: find.textContaining(text),
);

/// Minimal ASR service whose `/health` answer is delayed, so a widget test can
/// deterministically observe the `starting` window (and the disabled re-check
/// button inside it) without touching the shared FakeAsrServer.
class _SlowAsrServer {
  _SlowAsrServer._(this._server);

  static const Duration healthDelay = Duration(milliseconds: 700);

  final HttpServer _server;

  static Future<_SlowAsrServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final slow = _SlowAsrServer._(server);
    server.listen(slow._handle, onError: (Object _) {});
    return slow;
  }

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  Future<void> close() async {
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.uri.path == '/health') {
        await Future<void>.delayed(healthDelay);
      }
      final body = request.uri.path == '/v1/models'
          ? '{"object":"list","data":[]}'
          : '{"status":"ok"}';
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.json;
      // Same reason as FakeAsrServer._respondJson: a keep-alive response
      // leaves the client's 15 s idle-connection timer pending under FakeAsync.
      request.response.persistentConnection = false;
      request.response.write(body);
      await request.response.close();
    } catch (_) {
      // The client may have given up (test teardown / abort); nothing to do.
    }
  }
}
