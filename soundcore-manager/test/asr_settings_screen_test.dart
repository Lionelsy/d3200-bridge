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
//   * A1/U4「重新检查服务」：failed/unavailable/stopped 可点、starting 禁用、
//     探测成功只回到 stopped（不自动开启、不写配置）、失败保留 detail 与置灰；
//   * A5 保存失败：真实错误透出、旧配置/旧文件不被改写、修复后可重试；
//   * U10 分片/超时校验：非法与越界阻止保存，合法边界原样落盘；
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
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/state/asr_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import 'support/app_test_root.dart';
import 'support/asr_fakes.dart';

late AppTestRoot _root;
late File _settingsFile;

const _asrGroup = ValueKey('settings-asr-group');
const _urlField = ValueKey('settings-asr-base-url');
const _apiKeyField = ValueKey('settings-asr-api-key');
const _saveButton = ValueKey('settings-asr-save');
const _recheckButton = ValueKey('settings-asr-recheck');
const _chunkField = ValueKey('settings-asr-chunk-seconds');
const _timeoutField = ValueKey('settings-asr-timeout-ms');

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
    // A failed-save test plants a *directory* at `<settings>.tmp`; a plain
    // File.delete() would throw on it. Clear both shapes so one failing test
    // cannot poison the next setUp.
    final temporary = File('${_settingsFile.path}.tmp');
    if (await temporary.exists()) {
      await temporary.delete();
    } else {
      final temporaryDir = Directory('${_settingsFile.path}.tmp');
      if (await temporaryDir.exists()) {
        await temporaryDir.delete(recursive: true);
      }
    }
  });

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

  // ── A1/U4：显式「重新检查服务」 ─────────────────────────────────────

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
    expect(_textInside('重新检查服务'), findsOneWidget);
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

  // ── A5：保存失败可观察 ──────────────────────────────────────────────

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

  // ── U10：数值校验 ──────────────────────────────────────────────────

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
          AsrService.instance.settings.timeoutMs == 120000,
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
          AsrService.instance.settings.timeoutMs == 1000,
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
    expect(AsrService.instance.health.value, AsrServiceHealth.stopped);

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
    await _settleAndReanchorSaves(tester);
    expect(tester.takeException(), isNull);
  });
}

// ── 脚手架 ──────────────────────────────────────────────────────────────

Future<void> _writeSettings(AsrSettings settings) async {
  await _settingsFile.parent.create(recursive: true);
  await _settingsFile.writeAsString(jsonEncode(settings.toJson()));
}

/// Writes the raw bytes, bypassing [AsrSettings.toJson] clamping. Needed to
/// prove [AsrSettings.fromJson] still clamps an old/hand-edited file.
Future<void> _writeRawSettings(String raw) async {
  await _settingsFile.parent.create(recursive: true);
  await _settingsFile.writeAsString(raw);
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
  Size size = const Size(720, 1800),
  double textScale = 1,
}) async {
  final c = RecorderController(loadPersistedState: false);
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
      request.response.write(body);
      await request.response.close();
    } catch (_) {
      // The client may have given up (test teardown / abort); nothing to do.
    }
  }
}
