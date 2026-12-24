// Provider catalog + 「语音转文字」 profile editor modal + 「发送测试音频」.
//
// 被测面分三层：
//   * 纯数据：`transcription_presets.dart` 只保留合成测试音，
//     `transcription_provider_catalog.dart` 是 13 条统一服务目录；
//   * 新建/编辑服务弹窗：选预设只填表单（不联网/不写盘/不探测/不填 Key），
//     API Key 默认隐藏且可切换，语言策略，高级设置里的协议/模式，
//     whisper.cpp 强制原生 /inference 批量，手改字段保存与密码不落盘；
//   * 实测链路：真实 `AsrService.testProfile` + 假服务端验证 multipart/WAV
//     形状、结果面板（成功/空文本/400/401/404）、进行中禁用与减弱动态效果，
//     以及 `AsrService.testTranscription` 协议单测（确定测试音、busy、Key 规则、
//     错误映射、不触碰麦克风链路）。
//
// 约束（CONTRIBUTING §5 第 13 条）：测试永不连真实 127.0.0.1:17890；
// FakeAsrServer / FakePcmTap 都 bind port 0。每个用例使用独立 AppTestRoot
// 下的空 asr_profiles.json / asr_settings.json，保存链路用隔离 profile store
// 或 SettingsControlsController 替身。等待一律是条件轮询 `_settleAsync`，不 sleep。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_presets.dart';
import 'package:anker_recorder/platform/transcription_provider_catalog.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;
late File _profilesFile;
late File _legacySettingsFile;
late File _saveJournalFile;

const _dialogKey = ValueKey('settings-asr-profile-dialog');
const _labelField = ValueKey('settings-asr-label');
const _vendorField = ValueKey('settings-asr-vendor');
const _apiKeyField = ValueKey('settings-asr-api-key');
const _apiKeyVisibility = ValueKey('settings-asr-api-key-visibility');
const _urlField = ValueKey('settings-asr-base-url');
const _modelField = ValueKey('settings-asr-model');
const _languageField = ValueKey('settings-asr-language');
const _chunkField = ValueKey('settings-asr-chunk-seconds');
const _timeoutField = ValueKey('settings-asr-timeout-ms');
const _protocolField = ValueKey('settings-asr-protocol');
const _modeField = ValueKey('settings-asr-mode');
const _protocolHint = ValueKey('settings-asr-protocol-hint');
const _advancedToggle = ValueKey('settings-asr-advanced-toggle');
const _saveButton = ValueKey('settings-asr-save');
const _testButton = ValueKey('settings-asr-test');
const _testResult = ValueKey('settings-asr-test-result');
const _closeButton = ValueKey('settings-asr-dialog-close');
const _addButton = ValueKey('settings-asr-add');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 默认给所有 HttpClient 装「一律 400」的 mock；实测按钮要连
  // 本机 FakeAsrServer，必须恢复真实 loopback 连接。
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_presets_');
    final appDir = Directory(p.join(_root.root.path, AppPaths.appDirName));
    _profilesFile = File(p.join(appDir.path, 'asr_profiles.json'));
    _legacySettingsFile = File(p.join(appDir.path, 'asr_settings.json'));
    _saveJournalFile = File(p.join(appDir.path, 'asr_secret_save.json'));
    AsrSecretSaveJournal.debugFileOverride = _saveJournalFile;
  });

  tearDownAll(() async {
    await AsrService.instance.stop();
    AsrSecretSaveJournal.debugFileOverride = null;
    try {
      await AsrProfileStore.debugDrainPendingWrites().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    await AsrService.instance.stop();
    try {
      await AsrProfileStore.debugDrainPendingWrites().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {}
    final appDir = _profilesFile.parent;
    for (final name in const <String>[
      'asr_profiles.json',
      'asr_profiles.json.tmp',
      'asr_profiles.json.corrupt',
      'asr_settings.json',
      'asr_settings.json.tmp',
      'asr_secret_save.json',
      'asr_secret_save.json.tmp',
    ]) {
      final entity = File(p.join(appDir.path, name));
      if (await entity.exists()) await entity.delete();
      final dirEntity = Directory(p.join(appDir.path, name));
      if (await dirEntity.exists()) {
        await dirEntity.delete(recursive: true);
      }
    }
    final secretsDir = Directory(p.join(appDir.path, 'asr_secrets'));
    if (await secretsDir.exists()) {
      await secretsDir.delete(recursive: true);
    }
  });

  tearDown(clearSettingsSurfaceIsolation);

  // ── 纯数据：统一服务目录 ─────────────────────────────────────────────

  group('服务目录', () {
    test('恰好 13 条：地址不带 /v1 且可规范化、可派生端点，已移除服务商不存在', () {
      expect(transcriptionProviderCatalog, hasLength(13));
      final byId = {
        for (final entry in transcriptionProviderCatalog) entry.id: entry,
      };
      expect(byId.keys.toSet(), <String>{
        'openai',
        'groq',
        'siliconflow',
        'together',
        'mistral',
        'dashscope',
        'custom',
        'local',
        'whispercpp',
        'doubao',
        'xfyunIat',
        'xfyunLfasr',
        'xfyunRtasr',
      }, reason: '目录 id 是 UI key settings-asr-preset-<id> 的稳定标识');
      for (final removed in const <String>[
        'deepgramNova',
        'elevenLabsScribe',
        'togetherRealtime',
        'dashscopeParaformer',
        'dashscopeQwenAsr',
      ]) {
        expect(
          byId.containsKey(removed),
          isFalse,
          reason: '已移除的服务预设不得回到目录：$removed',
        );
        expect(findAsrProviderPreset(removed), isNull, reason: removed);
      }

      for (final entry in transcriptionProviderCatalog) {
        expect(entry.id.trim(), isNotEmpty);
        expect(entry.providerId.trim(), isNotEmpty);
        expect(entry.label.trim(), isNotEmpty, reason: '预设必须有可读标签');
        expect(entry.note.trim(), isNotEmpty, reason: '预设必须写清限制');
        expect(
          entry.providerId,
          isIn(const <String>[
            'openAi',
            'inference',
            'doubaoStream',
            'xfyunIat',
            'xfyunLfasr',
            'xfyunRtasr',
          ]),
          reason: entry.id,
        );
        expect(
          entry.baseUrl,
          isNot(contains('/v1')),
          reason: '客户端自己拼端点路径；地址带 /v1 会变成 /v1/v1/…',
        );
        final privacy = entry.privacyUrl;
        if (privacy != null) {
          expect(privacy, startsWith('https://'), reason: entry.id);
          expect(Uri.tryParse(privacy), isNotNull, reason: entry.id);
        }
        if (entry.baseUrl.isEmpty) {
          expect(
            entry.id,
            isIn(const <String>[
              'custom',
              'doubao',
              'xfyunIat',
              'xfyunLfasr',
              'xfyunRtasr',
            ]),
            reason: '空地址只允许没有默认端点的服务',
          );
          continue;
        }
        expect(
          normalizedAsrBaseUrl(entry.baseUrl),
          entry.baseUrl,
          reason: '预设地址必须原样通过 normalizedAsrBaseUrl（无尾斜杠、无 userInfo/查询串）',
        );
        expect(
          AsrEndpoint.tryParse(entry.baseUrl),
          isNotNull,
          reason: '预设地址必须能派生出探测/上传端点',
        );
      }

      expect(byId['whispercpp']!.label, 'whisper.cpp');
      expect(byId['whispercpp']!.note, contains('/inference'));
      expect(
        byId['whispercpp']!.note.toLowerCase(),
        contains('no key required'),
      );
      expect(byId['local']!.label, 'Local service');
      expect(byId['custom']!.label, 'Custom');
      expect(byId['dashscope']!.label, 'Alibaba Bailian');
      expect(findAsrProviderPreset('doubao')?.providerId, 'doubaoStream');
      expect(findAsrProviderPreset('dashscope')?.model, 'qwen3-asr-flash');
      expect(findAsrProviderPreset('missing'), isNull);
      expect(
        asrProviderPresets,
        hasLength(transcriptionProviderCatalog.length),
      );
      expect(
        asrProviderPresets.map((entry) => entry.id).toList(),
        transcriptionProviderCatalog.map((entry) => entry.id).toList(),
      );
    });

    test('目录每一项的全部字段精确匹配（含新增 dashscope 阿里云百炼）', () {
      final byId = {
        for (final entry in transcriptionProviderCatalog) entry.id: entry,
      };
      void expectEntry(
        String id, {
        required String providerId,
        required String baseUrl,
        required String model,
        required AsrMode mode,
        required AsrApiProtocol protocol,
        required String? language,
        required Map<String, Object?> options,
        required String? privacyUrl,
      }) {
        final entry = byId[id]!;
        expect(entry.providerId, providerId, reason: '$id.providerId');
        expect(entry.baseUrl, baseUrl, reason: '$id.baseUrl');
        expect(entry.model, model, reason: '$id.model');
        expect(entry.mode, mode, reason: '$id.mode');
        expect(entry.protocol, protocol, reason: '$id.protocol');
        expect(entry.language, language, reason: '$id.language');
        expect(entry.options, options, reason: '$id.options');
        expect(entry.privacyUrl, privacyUrl, reason: '$id.privacyUrl');
        expect(entry.label.trim(), isNotEmpty, reason: '$id.label');
        expect(entry.note.trim(), isNotEmpty, reason: '$id.note');
      }

      expectEntry(
        'openai',
        providerId: 'openAi',
        baseUrl: 'https://api.openai.com',
        model: 'gpt-transcribe',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.openAi,
        language: '',
        options: const <String, Object?>{
          'fieldProfile': 'openai',
          'languageField': 'languages[]',
        },
        privacyUrl: 'https://openai.com/policies/privacy-policy',
      );
      expectEntry(
        'groq',
        providerId: 'openAi',
        baseUrl: 'https://api.groq.com/openai',
        model: 'whisper-large-v3-turbo',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{'fieldProfile': 'openai'},
        privacyUrl: 'https://groq.com/privacy-policy',
      );
      expectEntry(
        'siliconflow',
        providerId: 'openAi',
        baseUrl: 'https://api.siliconflow.cn',
        model: 'FunAudioLLM/SenseVoiceSmall',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.openAi,
        language: '',
        options: const <String, Object?>{'fieldProfile': 'minimal'},
        privacyUrl: 'https://siliconflow.cn/privacy-policy',
      );
      expectEntry(
        'together',
        providerId: 'openAi',
        baseUrl: 'https://api.together.ai',
        model: 'openai/whisper-large-v3',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{'fieldProfile': 'together'},
        privacyUrl: 'https://www.together.ai/privacy',
      );
      expectEntry(
        'mistral',
        providerId: 'openAi',
        baseUrl: 'https://api.mistral.ai',
        model: 'voxtral-mini-transcribe-3-0',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{'fieldProfile': 'mistral'},
        privacyUrl: 'https://mistral.ai/terms#privacy-policy',
      );
      expectEntry(
        'dashscope',
        providerId: 'openAi',
        baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode',
        model: 'qwen3-asr-flash',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{'fieldProfile': 'openai'},
        privacyUrl: 'https://www.aliyun.com/privacy',
      );
      expectEntry(
        'custom',
        providerId: 'openAi',
        baseUrl: '',
        model: '',
        mode: AsrMode.auto,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{'fieldProfile': 'openai'},
        privacyUrl: null,
      );
      expectEntry(
        'local',
        providerId: 'openAi',
        baseUrl: 'http://127.0.0.1:8390',
        model: '',
        mode: AsrMode.auto,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{'authMode': 'none'},
        privacyUrl: null,
      );
      expectEntry(
        'whispercpp',
        providerId: 'inference',
        baseUrl: 'http://127.0.0.1:8080',
        model: '',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.inference,
        language: null,
        options: const <String, Object?>{},
        privacyUrl: null,
      );
      expectEntry(
        'doubao',
        providerId: 'doubaoStream',
        baseUrl: '',
        model: '',
        mode: AsrMode.stream,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
        },
        privacyUrl: 'https://www.volcengine.com/docs/6561/1354868',
      );
      expectEntry(
        'xfyunIat',
        providerId: 'xfyunIat',
        baseUrl: '',
        model: '',
        mode: AsrMode.stream,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{},
        privacyUrl: 'https://www.xfyun.cn/doc/policy/privacy.html',
      );
      expectEntry(
        'xfyunLfasr',
        providerId: 'xfyunLfasr',
        baseUrl: '',
        model: '',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{'fileMode': 'auto'},
        privacyUrl: 'https://www.xfyun.cn/doc/policy/privacy.html',
      );
      expectEntry(
        'xfyunRtasr',
        providerId: 'xfyunRtasr',
        baseUrl: '',
        model: '',
        mode: AsrMode.stream,
        protocol: AsrApiProtocol.openAi,
        language: null,
        options: const <String, Object?>{},
        privacyUrl: 'https://www.xfyun.cn/doc/policy/privacy.html',
      );
    });

    test('语言策略：OpenAI 与 SiliconFlow 预设清空（空串），其余预设保留用户输入（null）', () {
      final byId = {
        for (final entry in transcriptionProviderCatalog) entry.id: entry,
      };
      expect(
        byId['openai']!.language,
        '',
        reason: '该模型用 languages 数组，选 OpenAI 预设必须清空语言',
      );
      expect(
        byId['siliconflow']!.language,
        '',
        reason: 'SiliconFlow minimal 字段档不发 language，选预设清空语言',
      );
      for (final id in const <String>[
        'groq',
        'together',
        'mistral',
        'dashscope',
        'custom',
        'local',
        'whispercpp',
        'doubao',
        'xfyunIat',
        'xfyunLfasr',
        'xfyunRtasr',
      ]) {
        expect(byId[id]!.language, isNull, reason: '$id 预设不得静默覆盖用户输入的语言');
      }
    });

    test('transcription_presets.dart 只保留测试音纯数据；目录无 I/O 与本地模型 token', () {
      for (final name in const <String>[
        'transcription_presets.dart',
        'transcription_provider_catalog.dart',
      ]) {
        final file = File(p.join('lib', 'platform', name));
        expect(
          file.existsSync(),
          isTrue,
          reason: '预设文件必须存在于 lib/platform：$name',
        );
        final lower = file.readAsStringSync().toLowerCase();
        for (final forbidden in const <String>[
          'File(',
          'Process.',
          'models/',
          'safetensors',
          'checkpoint',
          'asr/env',
          'python',
        ]) {
          expect(
            lower,
            isNot(contains(forbidden.toLowerCase())),
            reason: '$name 必须保持纯数据（命中 $forbidden）',
          );
        }
      }

      final presetsSource = File(
        p.join('lib', 'platform', 'transcription_presets.dart'),
      ).readAsStringSync();
      expect(presetsSource, contains('Uint8List buildAsrTestPcm16k()'));
      for (final forbidden in const <String>[
        'asrPresets',
        'transcriptionProviderCatalog',
        'AsrProviderCatalogEntry',
        'transcription_provider_catalog',
        'baseUrl',
        'privacyUrl',
      ]) {
        expect(
          presetsSource,
          isNot(contains(forbidden)),
          reason: 'transcription_presets.dart 只保留合成测试音（命中 $forbidden）',
        );
      }

      // 地址只允许 http(s)：预设只描述 HTTP 服务；自定义/无默认端点由用户填写。
      for (final entry in transcriptionProviderCatalog) {
        if (entry.baseUrl.isEmpty) continue;
        expect(
          Uri.parse(entry.baseUrl).scheme,
          anyOf('http', 'https'),
          reason: '目录地址只允许 http(s)：${entry.baseUrl}',
        );
      }
    });
  });

  // ── 新建/编辑服务弹窗 ─────────────────────────────────────────────────

  group('服务弹窗：选预设只填表单', () {
    testWidgets('无配置时点云端模式直接打开弹窗；选预设只填表单：不联网、不写盘、不探测、不填 Key', (tester) async {
      final service = _isolatedService();
      addTearDown(service.dispose);
      final c = RecorderController(
        loadPersistedState: false,
        asrService: service,
      );
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      final healthBefore = service.health.value;

      await _openDialogViaCloudMode(tester, l);
      await _chooseVendor(tester, 'groq');

      expect(_fieldText(tester, _labelField), l.settingsAsrProviderGroq);
      expect(_fieldText(tester, _modelField), 'whisper-large-v3-turbo');
      expect(
        _fieldText(tester, _apiKeyField),
        isEmpty,
        reason: '选预设不得替用户填 Key',
      );
      expect(
        find.byKey(_urlField),
        findsNothing,
        reason: 'OpenAI 兼容预设的可选地址在折叠的高级设置里',
      );
      await _toggleAdvanced(tester);
      expect(_fieldText(tester, _urlField), 'https://api.groq.com/openai');
      expect(_fieldText(tester, _languageField), '');
      expect(_protocolSelection(tester), {AsrApiProtocol.openAi});
      expect(_modeSelection(tester), {AsrMode.batch});

      expect(server.requests, isEmpty, reason: '选预设不得联网');
      expect(service.health.value, healthBefore, reason: '选预设不得探测或改变 health');
      expect(
        await tester.runAsync(() => _profilesFile.exists()),
        isFalse,
        reason: '选预设不得写 asr_profiles.json',
      );
      expect(
        await tester.runAsync(() => _legacySettingsFile.exists()),
        isFalse,
        reason: '新流程不得写旧 asr_settings.json',
      );
      expect(c.asrProfiles, isEmpty);
      expect(c.activeAsrProfileId, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('API Key 默认隐藏且可切换显隐，切换不清空内容', (tester) async {
      final c = _EditorController();
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);

      expect(find.byKey(_apiKeyField), findsOneWidget);
      expect(
        _fieldObscured(tester, _apiKeyField),
        isTrue,
        reason: 'API Key 默认遮挡',
      );
      expect(find.byTooltip(l.asrSettingsShowKeyTooltip), findsOneWidget);
      expect(find.byKey(_apiKeyVisibility), findsOneWidget);

      await _tapAndSettle(tester, _apiKeyVisibility);
      expect(_fieldObscured(tester, _apiKeyField), isFalse);
      expect(find.byTooltip(l.asrSettingsHideKeyTooltip), findsOneWidget);

      await _enterField(tester, _apiKeyField, 'sk-visibility-1');
      expect(_fieldText(tester, _apiKeyField), 'sk-visibility-1');
      await _tapAndSettle(tester, _apiKeyVisibility);
      expect(_fieldObscured(tester, _apiKeyField), isTrue, reason: '再次隐藏后遮挡');
      expect(
        _fieldText(tester, _apiKeyField),
        'sk-visibility-1',
        reason: '显隐切换不得清空内容',
      );
      expect(find.byTooltip(l.asrSettingsShowKeyTooltip), findsOneWidget);

      await _tapAndSettle(tester, _apiKeyVisibility);
      expect(_fieldObscured(tester, _apiKeyField), isFalse);
      expect(_fieldText(tester, _apiKeyField), 'sk-visibility-1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('OpenAI 预设清空语言；Groq/本地预设保留用户已输入的语言', (tester) async {
      final c = _EditorController();
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);
      await _toggleAdvanced(tester);

      await _enterField(tester, _languageField, 'zh');
      await _chooseVendor(tester, 'groq');
      expect(
        _fieldText(tester, _languageField),
        'zh',
        reason: 'Groq 预设不得静默覆盖用户输入的语言',
      );

      await _chooseVendor(tester, 'local');
      expect(
        _fieldText(tester, _languageField),
        'zh',
        reason: '本地预设不得静默覆盖用户输入的语言',
      );
      expect(_fieldText(tester, _urlField), 'http://127.0.0.1:8390');
      expect(
        find.byKey(_apiKeyField),
        findsNothing,
        reason: '本地预设使用 no-auth，不显示 Key 字段',
      );

      await _chooseVendor(tester, 'openai');
      expect(
        _fieldText(tester, _languageField),
        isEmpty,
        reason: 'OpenAI 预设必须清空语言（该模型用 languages 数组）',
      );
      expect(_fieldText(tester, _modelField), 'gpt-transcribe');
      expect(tester.takeException(), isNull);
    });

    testWidgets('高级设置初始折叠；展开后可手改全部字段并保存手填值（不是预设值）', (tester) async {
      final c = _seededController();
      await _pumpSettings(tester, c);
      await _openDialogViaAdd(tester);

      for (final key in const <Key>[
        _urlField,
        _languageField,
        _chunkField,
        _timeoutField,
        _protocolField,
        _modeField,
      ]) {
        expect(find.byKey(key), findsNothing, reason: '高级设置初始折叠：$key');
      }

      await _chooseVendor(tester, 'groq');
      await _toggleAdvanced(tester);
      expect(find.byKey(_urlField), findsOneWidget);
      expect(find.byKey(_languageField), findsOneWidget);
      expect(find.byKey(_chunkField), findsOneWidget);
      expect(find.byKey(_timeoutField), findsOneWidget);
      expect(find.byKey(_protocolField), findsOneWidget);
      expect(find.byKey(_modeField), findsOneWidget);
      expect(_fieldText(tester, _urlField), 'https://api.groq.com/openai');
      expect(_fieldText(tester, _chunkField), '6');
      expect(_fieldText(tester, _timeoutField), '15000');

      await _enterField(tester, _labelField, 'My Groq');
      await _enterField(tester, _modelField, 'my-own-model');
      await _enterField(tester, _apiKeyField, 'form-key-7');
      await _enterField(tester, _urlField, 'http://127.0.0.1:8391');
      await _enterField(tester, _languageField, 'en');
      await _enterField(tester, _chunkField, '9');
      await _enterField(tester, _timeoutField, '20000');
      await _tapAndSettle(tester, _saveButton);

      expect(c.saveCalls, hasLength(1));
      final call = c.saveCalls.single;
      expect(call.profile.label, 'My Groq');
      expect(call.profile.provider, AsrProviderIds.openAi);
      expect(call.profile.baseUrl, 'http://127.0.0.1:8391');
      expect(call.profile.model, 'my-own-model');
      expect(call.profile.language, 'en');
      expect(call.profile.chunkSeconds, 9);
      expect(call.profile.timeoutMs, 20000);
      expect(call.profile.mode, AsrMode.batch);
      expect(call.profile.options['fieldProfile'], 'openai');
      expect(call.profile.options.containsKey('languageField'), isFalse);
      expect(call.secretFields?.apiKey, 'form-key-7');
      expect(call.clearSecret, isFalse);

      expect(c.savedProfiles, hasLength(1));
      final saved = c.savedProfiles.single;
      expect(saved.label, 'My Groq');
      expect(saved.model, 'my-own-model');
      expect(saved.secretRef, 'memory:${saved.id}');
      expect(
        saved.toJson().toString(),
        isNot(contains('form-key-7')),
        reason: '配置不得保存明文 Key',
      );
      expect(c.activeAsrProfileId, saved.id);
      expect(c.activeProfileSets, contains(saved.id));
      expect(find.byKey(_dialogKey), findsNothing, reason: '保存成功后弹窗关闭');
      expect(
        find.byKey(ValueKey('settings-asr-profile-${saved.id}')),
        findsOneWidget,
      );
      expect(
        await tester.runAsync(() => _legacySettingsFile.exists()),
        isFalse,
        reason: '新流程不得写旧 asr_settings.json',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('真实控制器保存：写入隔离 asr_profiles.json，手填值精确落盘且无明文 Key', (
      tester,
    ) async {
      final service = _isolatedService();
      addTearDown(service.dispose);
      final c = RecorderController(
        loadPersistedState: false,
        asrService: service,
      );
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);
      await _chooseVendor(tester, 'groq');
      await _enterField(tester, _labelField, 'Persisted Groq');
      await _enterField(tester, _modelField, 'persisted-model');
      await _enterField(tester, _apiKeyField, 'sk-persist-281');
      await _toggleAdvanced(tester);
      await _enterField(tester, _urlField, 'http://127.0.0.1:8393');
      await _enterField(tester, _languageField, 'en');
      await _enterField(tester, _chunkField, '9');
      await _enterField(tester, _timeoutField, '20000');
      await _tap(tester, _saveButton);
      await _settleAsync(
        tester,
        () =>
            c.asrProfiles.isNotEmpty &&
            c.activeAsrProfileId == c.asrProfiles.single.id,
        reason: '真实控制器保存完成',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(_dialogKey), findsNothing, reason: '保存完成后弹窗关闭');

      expect(c.asrProfiles, hasLength(1));
      final saved = c.asrProfiles.single;
      expect(saved.label, 'Persisted Groq');
      expect(saved.provider, AsrProviderIds.openAi);
      expect(saved.baseUrl, 'http://127.0.0.1:8393');
      expect(saved.model, 'persisted-model');
      expect(saved.language, 'en');
      expect(saved.chunkSeconds, 9);
      expect(saved.timeoutMs, 20000);
      expect(saved.mode, AsrMode.batch);
      expect(saved.options['fieldProfile'], 'openai');
      expect(saved.secretRef, startsWith('memory:'));
      expect(c.activeAsrProfileId, saved.id);

      final raw = (await tester.runAsync(() => _profilesFile.readAsString()))!;
      final json = jsonDecode(raw) as Map<String, dynamic>;
      expect(json['schema'], 2);
      expect(json['activeProfileId'], saved.id);
      final profiles = json['profiles'] as List<dynamic>;
      expect(profiles, hasLength(1));
      final savedJson = profiles.single as Map<String, dynamic>;
      expect(savedJson['id'], saved.id);
      expect(savedJson['label'], 'Persisted Groq');
      expect(savedJson['provider'], 'openAi');
      expect(savedJson['baseUrl'], 'http://127.0.0.1:8393');
      expect(savedJson['model'], 'persisted-model');
      expect(savedJson['language'], 'en');
      expect(savedJson['mode'], 'batch');
      expect(savedJson['chunkSeconds'], 9);
      expect(savedJson['timeoutMs'], 20000);
      expect(
        (savedJson['options'] as Map<String, dynamic>)['fieldProfile'],
        'openai',
      );
      expect(
        raw,
        isNot(contains('sk-persist-281')),
        reason: 'Profile JSON 不得含明文 Key',
      );
      expect(
        await tester.runAsync(() => _legacySettingsFile.exists()),
        isFalse,
        reason: '新流程不得写旧 asr_settings.json',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'whisper.cpp 预设填入原生 /inference 与批量：保留语言、禁用模式选择，保存 provider=inference/mode=batch',
      (tester) async {
        final c = _seededController();
        await _pumpSettings(tester, c);
        final l = lookupAppLocalizations(const Locale('zh'));
        await _openDialogViaAdd(tester);
        await _toggleAdvanced(tester);
        await _enterField(tester, _languageField, 'zh');
        await _chooseVendor(tester, 'whispercpp');

        expect(_fieldText(tester, _labelField), 'whisper.cpp');
        expect(_fieldText(tester, _urlField), 'http://127.0.0.1:8080');
        expect(
          find.byKey(_modelField),
          findsNothing,
          reason: '原生预设不填模型（也不发送 model）',
        );
        expect(
          find.byKey(_apiKeyField),
          findsNothing,
          reason: '原生 /inference 不需要 API Key',
        );
        expect(_fieldText(tester, _languageField), 'zh');
        expect(_protocolSelection(tester), {AsrApiProtocol.inference});
        expect(_modeSelection(tester), {AsrMode.batch});
        expect(
          tester
              .widget<SegmentedButton<AsrMode>>(find.byKey(_modeField))
              .onSelectionChanged,
          isNull,
          reason: '原生 /inference 强制批量并禁用模式选择',
        );
        expect(
          tester
              .widget<SegmentedButton<AsrApiProtocol>>(
                find.byKey(_protocolField),
              )
              .onSelectionChanged,
          isNotNull,
        );
        expect(find.byKey(_protocolHint), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(_protocolHint)).data,
          l.asrSettingsProtocolHint,
        );

        // 折叠高级设置后地址仍在主表单（原生服务必须填写地址）。
        await _toggleAdvanced(tester);
        expect(
          find.byKey(_urlField),
          findsOneWidget,
          reason: '原生 /inference 的地址在主表单',
        );
        expect(find.byKey(_languageField), findsNothing);

        await _tapAndSettle(tester, _saveButton);
        expect(c.saveCalls, hasLength(1));
        final call = c.saveCalls.single;
        expect(call.profile.provider, AsrProviderIds.inference);
        expect(call.profile.mode, AsrMode.batch);
        expect(call.profile.baseUrl, 'http://127.0.0.1:8080');
        expect(call.profile.model, isEmpty);
        expect(call.profile.language, 'zh');
        expect(call.profile.options, isEmpty);
        expect(call.secretFields, isNull);
        expect(call.clearSecret, isFalse);
        expect(c.savedProfiles, hasLength(1));
        final saved = c.savedProfiles.single;
        expect(saved.provider, AsrProviderIds.inference);
        expect(saved.mode, AsrMode.batch);
        expect(c.activeAsrProfileId, saved.id);
        expect(find.byKey(_dialogKey), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('高级设置里协议/模式选择器可交互：切原生协议强制批量并隐藏模型', (tester) async {
      final c = _EditorController();
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);
      await _chooseVendor(tester, 'custom');
      expect(find.byKey(_urlField), findsOneWidget, reason: '自定义预设在主表单显示必填地址');
      expect(find.byKey(_modelField), findsOneWidget);
      await _toggleAdvanced(tester);
      expect(_modeSelection(tester), {AsrMode.auto});

      await _tapFinderAndSettle(
        tester,
        find.descendant(
          of: find.byKey(_modeField),
          matching: find.text(l.asrConfigModeBatch),
        ),
      );
      expect(_modeSelection(tester), {AsrMode.batch});

      await _tapFinderAndSettle(
        tester,
        find.descendant(
          of: find.byKey(_protocolField),
          matching: find.text(l.asrConfigProtocolInference),
        ),
      );
      expect(_protocolSelection(tester), {AsrApiProtocol.inference});
      expect(_modeSelection(tester), {AsrMode.batch});
      expect(
        tester
            .widget<SegmentedButton<AsrMode>>(find.byKey(_modeField))
            .onSelectionChanged,
        isNull,
      );
      expect(find.byKey(_protocolHint), findsOneWidget);
      expect(find.byKey(_modelField), findsNothing);
      expect(find.byKey(_apiKeyField), findsNothing);
      expect(find.byKey(_urlField), findsOneWidget, reason: '切到原生协议后地址仍在主表单');
      expect(tester.takeException(), isNull);
    });
  });

  // ── 设置弹窗：发送测试音频 ────────────────────────────────────────────

  group('服务弹窗：发送测试音频', () {
    testWidgets('OpenAI 兼容自定义端点：只发一次 POST，multipart 与 WAV 形状固定，成功面板显示文本', (
      tester,
    ) async {
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      server.transcriptionText = (_) => '合成音测试通过';
      final service = AsrService.forTesting();
      addTearDown(service.dispose);
      final c = _EditorController(service: service);
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openCustomEndpointDialog(
        tester,
        baseUrl: server.baseUrl,
        apiKey: 'form-key-7',
      );

      await _tap(tester, _testButton);
      await _settleAsync(
        tester,
        () => server.batches.isNotEmpty,
        reason: '实测上传到达假服务',
      );
      await _settleAsync(
        tester,
        () => find.byKey(_testResult).evaluate().isNotEmpty,
        reason: '结果面板出现',
      );

      expect(c.testCalls, 1);
      expect(c.testedSavedProfile.single, isFalse);
      final tested = c.testedProfiles.single;
      expect(tested.provider, AsrProviderIds.openAi);
      expect(tested.baseUrl, server.baseUrl);
      expect(tested.model, 'my-form-model');
      expect(tested.language, 'zh');
      expect(tested.mode, AsrMode.auto);
      expect(tested.options['fieldProfile'], 'openai');
      expect(c.testedSecrets.single?.apiKey, 'form-key-7');
      expect(c.testResultHistory.single.kind, AsrTranscriptionTestKind.success);
      expect(c.testResultHistory.single.text, '合成音测试通过');

      expect(server.batches, hasLength(1), reason: '实测只发一次上传');
      expect(server.getPaths, isEmpty, reason: '实测不探测 /health 或 /v1/models');
      expect(server.sawStreamRequest, isFalse, reason: '实测只走批量端点，不握手流式');
      expect(server.transcriptionRequests, 1);
      final upload = server.batches.single;
      expect(upload.method, 'POST');
      expect(upload.uri.path, '/v1/audio/transcriptions');
      expect(upload.parts.map((part) => part.name).toList(), [
        'file',
        'response_format',
        'model',
        'language',
      ], reason: 'OpenAI 兼容 multipart 字段顺序固定');
      expect(upload.parts.first.filename, 'chunk.wav');
      expect(upload.parts.first.contentType, 'audio/wav');
      expect(upload.fields['response_format'], 'json');
      expect(upload.fields['model'], 'my-form-model');
      expect(upload.fields['language'], 'zh');
      expect(upload.fields.containsKey('languages[]'), isFalse);
      expect(upload.authorization, 'Bearer form-key-7');
      expect(upload.headers['transfer-encoding'], isNull);
      expect(upload.headers['content-length']?.single, isNotEmpty);

      final wav = upload.wav;
      expect(wav, isNotNull, reason: 'multipart 必须有 file 段');
      expect(wav!.riff, 'RIFF');
      expect(wav.wave, 'WAVE');
      expect(wav.sampleRate, 16000);
      expect(wav.channels, 1);
      expect(wav.bitsPerSample, 16);
      expect(wav.dataLength, 48000, reason: '1.5 s × 16 kHz × 2 B');
      expect(wav.duration, const Duration(milliseconds: 1500));

      expect(c.saveCalls, isEmpty, reason: '实测不得保存配置');
      expect(c.savedProfiles, isEmpty);
      expect(c.activeProfileSets, isEmpty);
      expect(find.byKey(_dialogKey), findsOneWidget, reason: '实测不关闭弹窗');
      expect(find.byKey(_testResult), findsOneWidget);
      final selectable = find.descendant(
        of: find.byKey(_testResult),
        matching: find.byType(SelectableText),
      );
      expect(selectable, findsOneWidget);
      expect(tester.widget<SelectableText>(selectable).data, '合成音测试通过');
      expect(
        find.descendant(
          of: find.byKey(_testResult),
          matching: find.text(l.asrSettingsTestResultHint),
        ),
        findsOneWidget,
      );
      expect(
        await tester.runAsync(() => _profilesFile.exists()),
        isFalse,
        reason: '实测不得把表单值写盘',
      );
      expect(
        await tester.runAsync(() => _legacySettingsFile.exists()),
        isFalse,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('原生 /inference：只发一次 POST，无 model、multipart 顺序固定，成功面板显示文本', (
      tester,
    ) async {
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      server.transcriptionText = (_) => '原生实测通过';
      final service = AsrService.forTesting();
      addTearDown(service.dispose);
      final c = _EditorController(service: service);
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);
      await _chooseVendor(tester, 'whispercpp');
      await _enterField(tester, _urlField, server.baseUrl);
      expect(find.byKey(_modelField), findsNothing);
      expect(find.byKey(_apiKeyField), findsNothing);
      await _toggleAdvanced(tester);
      await _enterField(tester, _languageField, 'zh');

      await _tap(tester, _testButton);
      await _settleAsync(
        tester,
        () => server.inferenceRequests == 1,
        reason: '原生实测上传到达假服务',
      );
      await _settleAsync(
        tester,
        () => find.byKey(_testResult).evaluate().isNotEmpty,
        reason: '结果面板出现',
      );

      expect(c.testCalls, 1);
      expect(c.testedSavedProfile.single, isFalse);
      final tested = c.testedProfiles.single;
      expect(tested.provider, AsrProviderIds.inference);
      expect(tested.mode, AsrMode.batch);
      expect(tested.baseUrl, server.baseUrl);
      expect(tested.model, isEmpty);
      expect(tested.language, 'zh');
      expect(c.testedSecrets.single, isNull);
      expect(c.testResultHistory.single.kind, AsrTranscriptionTestKind.success);
      expect(c.testResultHistory.single.text, '原生实测通过');

      expect(server.openAiTranscriptionRequests, 0);
      expect(server.inferenceRequests, 1);
      expect(server.getPaths, isEmpty, reason: '实测不探测 /health 或 /v1/models');
      expect(server.sawStreamRequest, isFalse, reason: '原生实测不握手流式');
      final upload = server.batches.single;
      expect(upload.method, 'POST');
      expect(upload.uri.path, '/inference');
      expect(upload.parts.map((part) => part.name).toList(), [
        'file',
        'response_format',
        'language',
      ], reason: '原生 multipart 顺序：file → response_format=json → language');
      expect(upload.parts.first.filename, 'chunk.wav');
      expect(upload.parts.first.contentType, 'audio/wav');
      expect(upload.fields['response_format'], 'json');
      expect(upload.fields['language'], 'zh');
      expect(
        upload.fields.containsKey('model'),
        isFalse,
        reason: '原生 /inference 不发送 model',
      );
      expect(upload.authorization, isNull, reason: '原生表单没有 Key 字段，匿名发送');
      expect(upload.headers['transfer-encoding'], isNull);
      expect(upload.headers['content-length']?.single, isNotEmpty);

      final wav = upload.wav;
      expect(wav, isNotNull);
      expect(wav!.riff, 'RIFF');
      expect(wav.wave, 'WAVE');
      expect(wav.sampleRate, 16000);
      expect(wav.channels, 1);
      expect(wav.bitsPerSample, 16);
      expect(wav.dataLength, 48000);
      expect(wav.duration, const Duration(milliseconds: 1500));

      expect(c.saveCalls, isEmpty, reason: '实测不得保存配置');
      expect(c.savedProfiles, isEmpty);
      expect(find.byKey(_dialogKey), findsOneWidget);
      expect(find.byKey(_testResult), findsOneWidget);
      final selectable = find.descendant(
        of: find.byKey(_testResult),
        matching: find.byType(SelectableText),
      );
      expect(selectable, findsOneWidget);
      expect(tester.widget<SelectableText>(selectable).data, '原生实测通过');
      expect(await tester.runAsync(() => _profilesFile.exists()), isFalse);
      expect(
        await tester.runAsync(() => _legacySettingsFile.exists()),
        isFalse,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('200 但 text 为空：显示明确空文本结论，不当作成功', (tester) async {
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      server.transcriptionText = (_) => '';
      final service = AsrService.forTesting();
      addTearDown(service.dispose);
      final c = _EditorController(service: service);
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openCustomEndpointDialog(
        tester,
        baseUrl: server.baseUrl,
        apiKey: 'k-empty',
        language: '',
      );

      await _tap(tester, _testButton);
      await _settleAsync(
        tester,
        () => find.byKey(_testResult).evaluate().isNotEmpty,
        reason: '结果面板出现',
      );

      expect(
        c.testResultHistory.single.kind,
        AsrTranscriptionTestKind.emptyText,
      );
      expect(c.testResultHistory.single.text, isNull);
      expect(
        _resultPanelText(tester),
        contains(l.asrTestEmptyText),
        reason: '空文本必须给出与成功不同的明确结论',
      );
      expect(
        find.descendant(
          of: find.byKey(_testResult),
          matching: find.byType(SelectableText),
        ),
        findsNothing,
        reason: '空文本不得渲染成成功结果',
      );
      expect(server.transcriptionRequests, 1, reason: '失败不得自动重试');
      expect(tester.takeException(), isNull);
    });

    for (final status in const <int>[400, 401, 404]) {
      testWidgets('实测失败 $status：给出可执行原因，结果面板不回显响应体或 Key', (tester) async {
        final server = (await tester.runAsync(FakeAsrServer.start))!;
        addTearDown(server.close);
        server.transcriptionStatus = status;
        final service = AsrService.forTesting();
        addTearDown(service.dispose);
        final c = _EditorController(service: service);
        await _pumpSettings(tester, c);
        final l = lookupAppLocalizations(const Locale('zh'));
        await _openCustomEndpointDialog(
          tester,
          baseUrl: server.baseUrl,
          apiKey: 'sk-preset-test-281',
          language: '',
        );

        await _tap(tester, _testButton);
        await _settleAsync(
          tester,
          () => find.byKey(_testResult).evaluate().isNotEmpty,
          reason: '结果面板出现',
        );

        final panel = _resultPanelText(tester);
        expect(panel, isNot(contains('failed')), reason: '不得回显服务端响应体');
        expect(panel, isNot(contains('"error"')), reason: '不得回显服务端响应体');
        expect(panel, isNot(contains('Bearer')), reason: '不得回显鉴权头');
        expect(
          panel,
          isNot(contains('sk-preset-test-281')),
          reason: '不得回显 API Key',
        );
        expect(
          find.descendant(
            of: find.byKey(_testResult),
            matching: find.byType(SelectableText),
          ),
          findsNothing,
          reason: '失败结果不得渲染成成功文本',
        );
        switch (status) {
          case 400:
            expect(panel, contains(l.asrTestHttp400));
            expect(panel, contains('模型'), reason: '400 要指向模型名/参数');
            expect(
              c.testResultHistory.single.kind,
              AsrTranscriptionTestKind.httpFailure,
            );
            expect(c.testResultHistory.single.statusCode, 400);
          case 401:
            expect(panel, contains(l.asrTestAuthFailed('401')));
            expect(panel, contains('鉴权失败'));
            expect(
              c.testResultHistory.single.kind,
              AsrTranscriptionTestKind.authFailed,
            );
            expect(c.testResultHistory.single.statusCode, 401);
          case 404:
            expect(panel, contains(l.asrTestHttp404));
            expect(panel, contains('/v1'), reason: '404 要提示地址不要带 /v1');
            expect(
              c.testResultHistory.single.kind,
              AsrTranscriptionTestKind.httpFailure,
            );
            expect(c.testResultHistory.single.statusCode, 404);
        }
        expect(server.transcriptionRequests, 1, reason: '失败不得自动重试');
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('实测进行中：保存/实测/关闭与下拉禁用；结束后恢复并显示结果', (tester) async {
      final c = _EditorController();
      final gate = Completer<AsrTranscriptionTestResult>();
      c.testGate = gate;
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);

      await _tap(tester, _testButton);
      await tester.pump();
      expect(c.testCalls, 1);
      expect(_onPressedOf(tester, _saveButton), isNull, reason: '实测进行中不得保存配置');
      expect(_onPressedOf(tester, _testButton), isNull, reason: '实测进行中不得重入');
      expect(
        tester.widget<IconButton>(find.byKey(_closeButton)).onPressed,
        isNull,
        reason: '实测进行中不得关闭弹窗',
      );
      expect(
        tester
            .widget<DropdownButton<String>>(find.byKey(_vendorField))
            .onChanged,
        isNull,
        reason: '实测进行中不得切换服务商',
      );
      expect(find.byKey(_testResult), findsNothing);

      gate.complete(
        const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.success,
          message: '测试音频转写成功',
          text: '完成',
        ),
      );
      await _settleAsync(
        tester,
        () => find.byKey(_testResult).evaluate().isNotEmpty,
        reason: '实测结束并显示结果',
      );
      expect(_onPressedOf(tester, _saveButton), isNotNull);
      expect(_onPressedOf(tester, _testButton), isNotNull);
      expect(
        tester.widget<IconButton>(find.byKey(_closeButton)).onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<DropdownButton<String>>(find.byKey(_vendorField))
            .onChanged,
        isNotNull,
      );
      expect(c.testCalls, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('保存进行中：保存/实测/关闭禁用；完成后弹窗关闭并保存', (tester) async {
      final c = _seededController();
      final gate = Completer<void>();
      c.saveGate = gate;
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaAdd(tester);
      await _chooseVendor(tester, 'groq');
      await _enterField(tester, _apiKeyField, 'form-key-save');

      await _tap(tester, _saveButton);
      await tester.pump();
      expect(c.saveCalls, hasLength(1));
      expect(c.savedProfiles, isEmpty, reason: '保存尚未完成');
      expect(_onPressedOf(tester, _saveButton), isNull, reason: '保存进行中不得重入');
      expect(_onPressedOf(tester, _testButton), isNull, reason: '保存进行中不得实测');
      expect(
        tester.widget<IconButton>(find.byKey(_closeButton)).onPressed,
        isNull,
        reason: '保存进行中不得关闭弹窗',
      );
      expect(find.byKey(_dialogKey), findsOneWidget);

      gate.complete();
      await _settleAsync(
        tester,
        () =>
            c.savedProfiles.isNotEmpty &&
            c.activeAsrProfileId == c.savedProfiles.single.id,
        reason: '保存完成',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(_dialogKey), findsNothing, reason: '保存完成后弹窗关闭');
      expect(c.savedProfiles, hasLength(1));
      expect(c.savedProfiles.single.label, l.settingsAsrProviderGroq);
      expect(c.activeAsrProfileId, c.savedProfiles.single.id);
      expect(tester.takeException(), isNull);
    });

    testWidgets('实测中的指示器在减弱动态效果时不再排帧', (tester) async {
      final c = _EditorController();
      final gate = Completer<AsrTranscriptionTestResult>();
      c.testGate = gate;
      await _pumpSettings(tester, c, disableAnimations: true);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);

      await _tap(tester, _testButton);
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 100));

      expect(c.testCalls, 1);
      expect(find.text(l.asrSettingsTesting), findsOneWidget);
      final spinner = find.descendant(
        of: find.byKey(_testButton),
        matching: find.byType(CircularProgressIndicator),
      );
      expect(spinner, findsOneWidget);
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: '减弱动态效果时实测指示器不得持续驱动帧调度',
      );
      expect(tester.takeException(), isNull);

      gate.complete(
        const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.success,
          message: '测试音频转写成功',
          text: '完成',
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(spinner, findsNothing);
    });

    testWidgets('实测中的指示器在正常动态效果下继续排帧', (tester) async {
      final c = _EditorController();
      final gate = Completer<AsrTranscriptionTestResult>();
      c.testGate = gate;
      await _pumpSettings(tester, c);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _openDialogViaCloudMode(tester, l);

      await _tap(tester, _testButton);
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 100));

      expect(c.testCalls, 1);
      expect(find.text(l.asrSettingsTesting), findsOneWidget);
      final spinner = find.descendant(
        of: find.byKey(_testButton),
        matching: find.byType(CircularProgressIndicator),
      );
      expect(spinner, findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isTrue);
      expect(tester.takeException(), isNull);

      gate.complete(
        const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.success,
          message: '测试音频转写成功',
          text: '完成',
        ),
      );
      await tester.pump();
      expect(spinner, findsNothing);
    });
  });

  // ── AsrService.testTranscription 协议单测 ─────────────────────────────

  group('AsrService.testTranscription', () {
    test('测试音确定性：1.5 s / 16 kHz / mono / 16-bit，两次生成字节完全相同', () {
      final first = buildAsrTestPcm16k();
      final second = buildAsrTestPcm16k();
      expect(first.length, 48000, reason: '1.5 s × 16000 Hz × 2 B');
      expect(listEquals(first, second), isTrue, reason: '不得使用随机数或时间');

      final wav = WavProbe.tryParse(buildWav16k(first));
      expect(wav, isNotNull);
      expect(wav!.riff, 'RIFF');
      expect(wav.wave, 'WAVE');
      expect(wav.sampleRate, 16000);
      expect(wav.channels, 1);
      expect(wav.bitsPerSample, 16);
      expect(wav.dataLength, 48000);
      expect(wav.duration, const Duration(milliseconds: 1500));

      // 合成音必须有实际幅度（静音测试音没有意义），并保持在安全电平内。
      final view = ByteData.sublistView(first);
      var peak = 0;
      for (var i = 0; i < first.length ~/ 2; i++) {
        final sample = view.getInt16(i * 2, Endian.little).abs();
        if (sample > peak) peak = sample;
      }
      expect(peak, greaterThan(3000), reason: '幅度不得低于约 0.09 FS（静音测试音没有意义）');
      expect(peak, lessThan(20000), reason: '双音叠加后也不得接近满幅削波');
    });

    test('重入返回 busy：第一次未完成时第二次立即 busy，只发生一次上传', () async {
      final gate = Completer<String>();
      final recording = RecordingHttpClient(
        onTranscribe: (uri, wav, bearer, model, language) => gate.future,
      );
      final service = AsrService.forTesting(httpClient: recording);
      addTearDown(service.dispose);

      final first = service.testTranscription(
        baseUrl: 'http://127.0.0.1:1',
        model: 'm',
        language: '',
        timeoutMs: 5000,
        apiKey: 'k',
      );
      final second = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:1',
        model: 'm',
        language: '',
        timeoutMs: 5000,
        apiKey: 'k',
      );
      expect(second.kind, AsrTranscriptionTestKind.busy);
      expect(second.message, isNotEmpty);
      expect(recording.uploads, hasLength(1), reason: '重入不得再发一次上传');

      gate.complete('好的');
      final firstResult = await first;
      expect(firstResult.kind, AsrTranscriptionTestKind.success);
      expect(firstResult.text, '好的');
      expect(recording.uploads, hasLength(1));
    });

    test('新地址 + 空 Key（旧配置有 Key）：keyRequired，零请求且不读取已存 Key', () async {
      final store = RecordingSecretStore(initial: 'stored-key');
      final recording = RecordingHttpClient(
        onGet: (uri, bearer) async =>
            AsrHttpResult(statusCode: 200, body: Uint8List(0)),
        onTranscribe: (uri, wav, bearer, model, language) async => 'never',
      );
      final service = AsrService.forTesting(
        settingsLoader: () async => const AsrSettings(
          baseUrl: 'http://127.0.0.1:8390',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
          model: 'saved-model',
        ),
        secretStore: store,
        httpClient: recording,
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final result = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:8391',
        model: 'new-model',
        language: '',
        timeoutMs: 5000,
      );
      expect(result.kind, AsrTranscriptionTestKind.keyRequired);
      expect(result.message, contains('API Key'), reason: '必须告诉用户给新地址补 Key');
      expect(recording.uploads, isEmpty, reason: '不得把已存 Key 发往新地址');
      expect(recording.gets, isEmpty);
      expect(store.readCalls, 0, reason: '新地址根本不该读取已保存的 Key');
    });

    test('未保存任何 Key 时，未保存的新地址允许匿名实测；表单 Key 不写入设置', () async {
      final recording = RecordingHttpClient(
        onTranscribe: (uri, wav, bearer, model, language) async => '好的',
      );
      // 默认设置：没有服务地址，也没有 apiKeyRef——等价于「刚选中本地服务预设、
      // 还没保存」的状态。此时实测必须直接匿名发出，而不是报 keyRequired。
      final service = AsrService.forTesting(httpClient: recording);
      addTearDown(service.dispose);
      await service.loadSettings();
      expect(service.settings.apiKeyRef, isNull);

      final result = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:8391',
        model: 'whisper-1',
        language: '',
        timeoutMs: 5000,
      );

      expect(result.kind, AsrTranscriptionTestKind.success);
      expect(result.text, '好的');
      expect(recording.uploads, hasLength(1), reason: '一次实测只发一次上传');
      expect(
        recording.uploads.single.bearer,
        isNull,
        reason: '没有任何已保存的 Key 时匿名发送，不得凭空造出 Authorization',
      );
      expect(service.settings, const AsrSettings(), reason: '实测不得写配置');
    });

    test('已保存 Key 且地址未变：表单留空时复用已存 Key；换地址时必须用表单 Key', () async {
      const savedBaseUrl = 'http://127.0.0.1:8392';
      final store = RecordingSecretStore(initial: 'stored-key');
      final recording = RecordingHttpClient(
        onTranscribe: (uri, wav, bearer, model, language) async => '好的',
      );
      final service = AsrService.forTesting(
        settingsLoader: () async => const AsrSettings(
          baseUrl: savedBaseUrl,
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
          model: 'saved-model',
        ),
        secretStore: store,
        httpClient: recording,
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final sameAddress = await service.testTranscription(
        baseUrl: savedBaseUrl,
        model: 'saved-model',
        language: '',
        timeoutMs: 5000,
      );
      expect(sameAddress.kind, AsrTranscriptionTestKind.success);
      expect(
        recording.uploads.single.bearer,
        'stored-key',
        reason: '地址与已保存配置一致时，表单留空代表沿用已存 Key',
      );
      expect(store.readCalls, 1);

      final otherAddress = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:8393',
        model: 'saved-model',
        language: '',
        timeoutMs: 5000,
        apiKey: 'form-key',
      );
      expect(otherAddress.kind, AsrTranscriptionTestKind.success);
      expect(
        recording.uploads.last.bearer,
        'form-key',
        reason: '发往新地址的只能是用户为该地址填写的 Key',
      );
      expect(
        recording.uploads.last.bearer,
        isNot('stored-key'),
        reason: '已保存的 Key 绝不能发往其他地址',
      );
      expect(store.readCalls, 1, reason: '表单已提供 Key 时不得再去读取已保存的 Key');
    });

    test('非法地址：invalidUrl，零请求', () async {
      final recording = RecordingHttpClient(
        onTranscribe: (uri, wav, bearer, model, language) async => 'never',
      );
      final service = AsrService.forTesting(httpClient: recording);
      addTearDown(service.dispose);

      final result = await service.testTranscription(
        baseUrl: 'ftp://127.0.0.1:1',
        model: '',
        language: '',
        timeoutMs: 5000,
        apiKey: 'k',
      );
      expect(result.kind, AsrTranscriptionTestKind.invalidUrl);
      expect(result.message, isNotEmpty);
      expect(recording.uploads, isEmpty);
      expect(recording.gets, isEmpty);
    });

    test('200 但不是转写文本：notText，不把错误 JSON 当成功', () async {
      final recording = RecordingHttpClient(
        onTranscribe: (uri, wav, bearer, model, language) async =>
            '{"error":"unsupported"}',
      );
      final service = AsrService.forTesting(httpClient: recording);
      addTearDown(service.dispose);

      final result = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:1',
        model: '',
        language: '',
        timeoutMs: 5000,
        apiKey: 'k',
      );
      expect(result.kind, AsrTranscriptionTestKind.notText);
      expect(result.message, isNotEmpty);
    });

    test('传输失败分类：401/400/超时/网络分别映射并保留状态码', () async {
      final cases =
          <
            ({
              AsrTransportException error,
              AsrTranscriptionTestKind kind,
              int? status,
            })
          >[
            (
              error: const AsrTransportException(
                AsrTransportFailure.auth,
                '鉴权',
                statusCode: 401,
              ),
              kind: AsrTranscriptionTestKind.authFailed,
              status: 401,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.http,
                'HTTP',
                statusCode: 400,
              ),
              kind: AsrTranscriptionTestKind.httpFailure,
              status: 400,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.timeout,
                '超时',
              ),
              kind: AsrTranscriptionTestKind.timeout,
              status: null,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.network,
                '网络',
              ),
              kind: AsrTranscriptionTestKind.network,
              status: null,
            ),
          ];
      for (final item in cases) {
        final recording = RecordingHttpClient(
          onTranscribe: (uri, wav, bearer, model, language) async {
            throw item.error;
          },
        );
        final service = AsrService.forTesting(httpClient: recording);
        final result = await service.testTranscription(
          baseUrl: 'http://127.0.0.1:1',
          model: '',
          language: '',
          timeoutMs: 5000,
          apiKey: 'k',
        );
        expect(
          result.kind,
          item.kind,
          reason: '${item.error.kind} 必须映射为 ${item.kind}',
        );
        if (item.status != null) {
          expect(result.statusCode, item.status, reason: '状态码要透传给结果');
        }
        expect(result.message, isNotEmpty);
        if (item.kind == AsrTranscriptionTestKind.network) {
          expect(result.message, contains('网络'), reason: '网络失败沿用已脱敏的异常文案');
        }
        await service.dispose();
      }
    });

    test('实测不触碰麦克风链路：不连 PcmTap、不改 health、不发 session 事件', () async {
      final tap = await FakePcmTap.start();
      addTearDown(tap.close);
      final recording = RecordingHttpClient(
        onTranscribe: (uri, wav, bearer, model, language) async => 'ok',
      );
      final service = AsrService.forTesting(
        pcmPort: tap.port,
        httpClient: recording,
      );
      addTearDown(service.dispose);
      final events = <AsrEvent>[];
      final subscription = service.events.listen(events.add);
      addTearDown(subscription.cancel);
      final healthBefore = service.health.value;
      final detailBefore = service.healthDetail.value;

      final result = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:1',
        model: '',
        language: '',
        timeoutMs: 5000,
        apiKey: 'k',
      );
      expect(result.kind, AsrTranscriptionTestKind.success);
      expect(tap.acceptedCount, 0, reason: '实测不得连接 PcmTap');
      expect(tap.clientCount, 0);
      expect(service.health.value, healthBefore, reason: '实测不得改 health');
      expect(
        service.healthDetail.value,
        detailBefore,
        reason: '实测不得改 healthDetail',
      );
      expect(service.settings, const AsrSettings(), reason: '实测不得写配置');
      expect(events, isEmpty, reason: '实测不得发 partial/final/error 事件');
    });
  });
}

// ── 脚手架 ──────────────────────────────────────────────────────────────

class _EditorController extends SettingsControlsController {
  _EditorController({this.service});

  final AsrService? service;
  Completer<AsrTranscriptionTestResult>? testGate;
  Completer<void>? saveGate;
  AsrTranscriptionTestResult? fixedTestResult;

  int testCalls = 0;
  final List<AsrProfile> testedProfiles = <AsrProfile>[];
  final List<AsrSecretBundle?> testedSecrets = <AsrSecretBundle?>[];
  final List<bool> testedSavedProfile = <bool>[];
  final List<AsrTranscriptionTestResult> testResultHistory =
      <AsrTranscriptionTestResult>[];
  final List<
    ({AsrProfile profile, AsrSecretBundle? secretFields, bool clearSecret})
  >
  saveCalls =
      <
        ({AsrProfile profile, AsrSecretBundle? secretFields, bool clearSecret})
      >[];

  @override
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) async {
    testCalls++;
    testedProfiles.add(profile);
    testedSecrets.add(secretFields);
    testedSavedProfile.add(savedProfile);
    final gate = testGate;
    final AsrTranscriptionTestResult result;
    if (gate != null) {
      result = await gate.future;
    } else if (service != null) {
      result = await service!.testProfile(
        profile,
        secretFields: secretFields,
        persistVerification: false,
      );
    } else {
      result =
          fixedTestResult ??
          const AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.success,
            message: '测试音频转写成功',
            text: '完成',
          );
    }
    testResultHistory.add(result);
    return result;
  }

  @override
  Future<AsrProfileSaveResult> saveAsrProfile({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) async {
    saveCalls.add((
      profile: profile,
      secretFields: secretFields,
      clearSecret: clearSecret,
    ));
    final gate = saveGate;
    if (gate != null) await gate.future;
    return super.saveAsrProfile(
      profile: profile,
      secretFields: secretFields,
      clearSecret: clearSecret,
    );
  }
}

_EditorController _seededController() {
  final c = _EditorController();
  c.profilesDocument = AsrProfilesDocument(
    activeProfileId: 'p_seed001',
    profiles: <AsrProfile>[
      AsrProfile(
        id: 'p_seed001',
        label: 'Seed',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://example.invalid',
        model: 'seed-model',
        mode: AsrMode.batch,
        options: const <String, Object?>{'fieldProfile': 'openai'},
        secretRef: 'memory:p_seed001',
      ),
    ],
  );
  c.profileCredentials = <String, AsrProfileCredentialStatus>{
    'p_seed001': AsrProfileCredentialStatus.complete,
  };
  return c;
}

/// Isolated real profile service for the real-controller persistence tests:
/// `asr_profiles.json` lives under the per-file AppTestRoot, secrets stay in
/// process memory (never Keychain), and the journal points at the isolated
/// file installed in `setUpAll`.
AsrService _isolatedService() {
  return AsrService.forTesting(
    profileStore: AsrProfileStore(
      fileResolver: () async => _profilesFile,
      legacyFileResolver: () async => _legacySettingsFile,
    ),
    profileSecretStore: MemoryAsrSecretBundleStore(),
    saveJournal: const AsrSecretSaveJournal(),
  );
}

Future<RecorderController> _pumpSettings(
  WidgetTester tester,
  RecorderController controller, {
  bool disableAnimations = false,
}) async {
  addTearDown(controller.dispose);
  tester.view.physicalSize = const Size(720, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  AppL10n.apply(const Locale('zh'));
  addTearDown(() => AppL10n.apply(const Locale('zh')));
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('zh'),
        supportedLocales: AppL10n.supportedLocales,
        localizationsDelegates: AppL10n.delegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: disableAnimations),
          child: child!,
        ),
        // 每次挂载都用新 key：同一用例内二次进入设置页必须重新 _load()。
        home: SettingsScreen(key: UniqueKey()),
      ),
    ),
  );
  await _settleAsync(
    tester,
    () => find.byKey(const ValueKey('settings-asr-hub')).evaluate().isNotEmpty,
    reason: '设置页读完 ASR 配置',
  );
  await tester.pump();
  return controller;
}

Future<void> _openDialogViaCloudMode(
  WidgetTester tester,
  AppLocalizations l,
) async {
  final cloud = find.text(l.settingsAsrModeCloud);
  await tester.ensureVisible(cloud);
  await tester.pump();
  await tester.tap(cloud);
  await tester.pumpAndSettle();
  expect(find.byKey(_dialogKey), findsOneWidget, reason: '无服务配置时点云端模式直接打开新建弹窗');
}

Future<void> _openDialogViaAdd(WidgetTester tester) async {
  await _tapAndSettle(tester, _addButton);
  expect(find.byKey(_dialogKey), findsOneWidget, reason: 'add 按钮打开新建弹窗');
}

Future<void> _chooseVendor(WidgetTester tester, String presetId) async {
  final vendor = find.byKey(_vendorField);
  await tester.ensureVisible(vendor);
  await tester.pump();
  await tester.tap(vendor);
  await tester.pumpAndSettle();
  final preset = find.byKey(ValueKey('settings-asr-preset-$presetId'));
  expect(preset, findsOneWidget, reason: 'vendor menu 里有预设 $presetId');
  await tester.ensureVisible(preset);
  await tester.pump();
  await tester.tap(preset);
  await tester.pumpAndSettle();
}

Future<void> _toggleAdvanced(WidgetTester tester) async {
  final l = lookupAppLocalizations(const Locale('zh'));
  await _tapFinderAndSettle(
    tester,
    find.descendant(
      of: find.byKey(_advancedToggle),
      matching: find.text(l.settingsAsrAdvancedSettings),
    ),
  );
}

Future<void> _openCustomEndpointDialog(
  WidgetTester tester, {
  required String baseUrl,
  required String apiKey,
  String model = 'my-form-model',
  String language = 'zh',
}) async {
  final l = lookupAppLocalizations(const Locale('zh'));
  await _openDialogViaCloudMode(tester, l);
  await _chooseVendor(tester, 'custom');
  expect(find.byKey(_urlField), findsOneWidget, reason: '自定义地址在主表单');
  expect(find.byKey(_modelField), findsOneWidget, reason: '自定义模型在主表单');
  await _enterField(tester, _urlField, baseUrl);
  await _enterField(tester, _modelField, model);
  if (apiKey.isNotEmpty) await _enterField(tester, _apiKeyField, apiKey);
  if (language.isNotEmpty) {
    await _toggleAdvanced(tester);
    await _enterField(tester, _languageField, language);
  }
}

Future<void> _tap(WidgetTester tester, Key key) async {
  final finder = find.byKey(key);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _tapAndSettle(WidgetTester tester, Key key) async {
  await _tapFinderAndSettle(tester, find.byKey(key));
}

Future<void> _tapFinderAndSettle(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Finder _textField(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

String _fieldText(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_textField(key)).controller!.text;

bool _fieldObscured(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_textField(key)).obscureText;

Future<void> _enterField(WidgetTester tester, Key key, String text) async {
  final field = _textField(key);
  await tester.ensureVisible(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
}

Set<AsrMode> _modeSelection(WidgetTester tester) =>
    tester.widget<SegmentedButton<AsrMode>>(find.byKey(_modeField)).selected;

Set<AsrApiProtocol> _protocolSelection(WidgetTester tester) => tester
    .widget<SegmentedButton<AsrApiProtocol>>(find.byKey(_protocolField))
    .selected;

VoidCallback? _onPressedOf(WidgetTester tester, Key key) =>
    tester.widget<ButtonStyleButton>(find.byKey(key)).onPressed;

/// Condition wait + real event-loop yielding (widget tests' FakeAsync needs
/// runAsync to let real file/network I/O finish). No fixed sleep: each round
/// yields only 2 ms.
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

/// Every string the result panel actually renders, regardless of whether it is
/// a plain [Text] or a [SelectableText].
String _resultPanelText(WidgetTester tester) {
  final panel = find.byKey(_testResult);
  final texts = <String>[
    for (final text in tester.widgetList<Text>(
      find.descendant(of: panel, matching: find.byType(Text)),
    ))
      text.data ?? text.textSpan?.toPlainText() ?? '',
    for (final editable in tester.widgetList<EditableText>(
      find.descendant(of: panel, matching: find.byType(EditableText)),
    ))
      editable.controller.text,
  ];
  return texts.join('\n');
}
