// 设置页 ASR 快速预设 + 「发送测试音频」实测。
//
// 被测面分三层：
//   * 纯数据：`lib/platform/transcription_presets.dart` 的预设表与合成测试音；
//   * 设置页行为：预设按钮只填表单（不写盘/不联网/不动 Key），实测按钮把
//     **表单现值**发一次批量上传并把结果画在结果面板；
//   * AsrService 协议：请求形状（只 POST 一次、multipart 字段、1.5 s 16 kHz
//     WAV）、结果映射、重入 busy、错误分类，以及「不触碰麦克风链路」。
//
// 约束（CONTRIBUTING §5 第 13 条）：测试永不连真实 127.0.0.1:17890；
// FakeAsrServer / FakePcmTap 都 bind port 0。设置页直接读生产单例
// `AsrService.instance`，所以本文件自建独立 AppTestRoot，并在 setUp 里
// stop() + 删除 asr_settings.json，保证用例之间不继承配置。
//
// 本文件的等待一律是「条件 + 截止时间」（`_settleAsync`），不 sleep 赌时序。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_presets.dart';
import 'package:anker_recorder/platform/transcription_provider_catalog.dart';
import 'package:anker_recorder/state/asr_settings_store.dart';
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
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;
late File _settingsFile;

const _asrGroup = ValueKey('settings-asr-group');
const _urlField = ValueKey('settings-asr-base-url');
const _apiKeyField = ValueKey('settings-asr-api-key');
const _modelField = ValueKey('settings-asr-model');
const _languageField = ValueKey('settings-asr-language');
const _modeField = ValueKey('settings-asr-mode');
const _protocolField = ValueKey('settings-asr-protocol');
const _chunkField = ValueKey('settings-asr-chunk-seconds');
const _timeoutField = ValueKey('settings-asr-timeout-ms');
const _saveButton = ValueKey('settings-asr-save');
const _recheckButton = ValueKey('settings-asr-recheck');
const _testButton = ValueKey('settings-asr-test');
const _testResult = ValueKey('settings-asr-test-result');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 默认给所有 HttpClient 装「一律 400」的 mock；实测按钮要连
  // 本机 FakeAsrServer，必须恢复真实 loopback 连接。
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_presets_');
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
    // 单例是本文件内的共享状态：每个用例都从「未启动、无配置」开始。
    await AsrService.instance.stop();
    // 上一个用例可能把一次保存留在已经结束的 FakeAsync zone 里（永不完成）。
    try {
      await AsrSettingsStore.debugDrainPendingWrites().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {}
    if (await _settingsFile.exists()) await _settingsFile.delete();
    // 保存失败用例可能在 `.tmp` 处留下目录；两种形态都清掉。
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

  tearDown(clearSettingsSurfaceIsolation);

  testWidgets('选择预设会标记未保存更改；API Key 默认隐藏且可切换显隐', (
    tester,
  ) async {
    await _pumpSettings(tester);
    const hint = ValueKey('settings-asr-unsaved-hint');
    const visibility = ValueKey('settings-asr-api-key-visibility');

    expect(find.byKey(hint), findsNothing, reason: '初始未修改不显示提示');
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isTrue,
      reason: 'API Key 默认遮挡',
    );
    expect(find.byKey(visibility), findsOneWidget);
    await tester.ensureVisible(find.byKey(visibility));
    await tester.pump();
    await tester.tap(find.byKey(visibility));
    await tester.pump();
    expect(
      tester.widget<TextField>(_textField(_apiKeyField)).obscureText,
      isFalse,
    );
    expect(find.byKey(hint), findsNothing, reason: '显隐切换不是未保存修改');

    await _tapPreset(tester, 'openai');
    expect(
      find.byKey(hint),
      findsOneWidget,
      reason: '选择预设改变表单值，应出现未保存提示',
    );
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  group('预设表', () {
    test('八条预设：地址不带 /v1、能被规范化，protocol/mode/model/note 齐全', () {
      expect(asrPresets, hasLength(8));
      final byId = {for (final preset in asrPresets) preset.id: preset};
      expect(
        byId.keys,
        containsAll(const [
          'openai',
          'groq',
          'local',
          'whispercpp',
          'siliconflow',
          'together',
          'mistral',
          'custom',
        ]),
        reason: '预设 id 是 UI key settings-asr-preset-<id> 的稳定标识',
      );
      for (final preset in asrPresets) {
        expect(preset.id.trim(), isNotEmpty);
        expect(preset.label.trim(), isNotEmpty, reason: '预设按钮必须有可读标签');
        expect(preset.note.trim(), isNotEmpty, reason: '预设必须写清限制（例如地址不要带 /v1）');
        expect(
          preset.baseUrl,
          isNot(contains('/v1')),
          reason: '客户端自己拼端点路径；地址带 /v1 会变成 /v1/v1/…',
        );
        if (preset.id == 'custom') {
          expect(preset.baseUrl, isEmpty, reason: '自定义预设的地址由用户填写');
          continue;
        }
        expect(
          normalizedAsrBaseUrl(preset.baseUrl),
          preset.baseUrl,
          reason: '预设地址必须原样通过 normalizedAsrBaseUrl（无尾斜杠、无 userInfo/查询串）',
        );
        expect(
          AsrEndpoint.tryParse(preset.baseUrl),
          isNotNull,
          reason: '预设地址必须能派生出探测/上传端点',
        );
      }
      expect(byId['openai']!.baseUrl, 'https://api.openai.com');
      expect(byId['openai']!.model, 'gpt-transcribe');
      expect(byId['openai']!.mode, AsrMode.batch);
      expect(byId['openai']!.protocol, AsrApiProtocol.openAi);
      expect(byId['groq']!.baseUrl, 'https://api.groq.com/openai');
      expect(byId['groq']!.model, 'whisper-large-v3-turbo');
      expect(byId['groq']!.mode, AsrMode.batch);
      expect(byId['groq']!.protocol, AsrApiProtocol.openAi);
      expect(byId['local']!.baseUrl, 'http://127.0.0.1:8390');
      expect(byId['local']!.model, '', reason: '本地服务模型留空用服务端默认');
      expect(byId['local']!.mode, AsrMode.auto);
      expect(byId['local']!.protocol, AsrApiProtocol.openAi);
      expect(byId['whispercpp']!.label, 'whisper.cpp');
      expect(byId['whispercpp']!.baseUrl, 'http://127.0.0.1:8080');
      expect(byId['whispercpp']!.model, '', reason: '原生预设不填模型（也不发送 model）');
      expect(byId['whispercpp']!.mode, AsrMode.batch);
      expect(byId['whispercpp']!.protocol, AsrApiProtocol.inference);
      expect(byId['whispercpp']!.language, isNull, reason: '保留用户输入的语言');
      expect(byId['whispercpp']!.note, contains('/inference'));
      expect(byId['whispercpp']!.note, contains('免 Key'));
      expect(byId['siliconflow']!.baseUrl, 'https://api.siliconflow.cn');
      expect(byId['siliconflow']!.model, 'FunAudioLLM/SenseVoiceSmall');
      expect(byId['siliconflow']!.mode, AsrMode.batch);
      expect(byId['siliconflow']!.protocol, AsrApiProtocol.openAi);
      expect(byId['siliconflow']!.options['fieldProfile'], 'minimal');
      expect(byId['together']!.baseUrl, 'https://api.together.ai');
      expect(byId['together']!.model, 'openai/whisper-large-v3');
      expect(byId['together']!.mode, AsrMode.batch);
      expect(byId['together']!.protocol, AsrApiProtocol.openAi);
      expect(byId['together']!.options['fieldProfile'], 'together');
      expect(byId['mistral']!.baseUrl, 'https://api.mistral.ai');
      expect(byId['mistral']!.model, 'voxtral-mini-transcribe-3-0');
      expect(byId['mistral']!.mode, AsrMode.batch);
      expect(byId['mistral']!.protocol, AsrApiProtocol.openAi);
      expect(byId['mistral']!.options['fieldProfile'], 'mistral');
      expect(byId['custom']!.baseUrl, '');
      expect(byId['custom']!.model, '');
      expect(byId['custom']!.mode, AsrMode.auto);
      expect(byId['custom']!.protocol, AsrApiProtocol.openAi);
      expect(byId['custom']!.options['fieldProfile'], 'openai');

      expect(transcriptionProviderCatalog, hasLength(17));
      final catalog = {
        for (final entry in transcriptionProviderCatalog) entry.id: entry,
      };
      expect(
        catalog.keys.toSet(),
        <String>{
          'openai',
          'groq',
          'siliconflow',
          'together',
          'mistral',
          'custom',
          'local',
          'whispercpp',
          'doubao',
          'xfyunIat',
          'xfyunLfasr',
          'xfyunRtasr',
          'dashscopeParaformer',
          'dashscopeQwenAsr',
          'deepgramNova',
          'elevenLabsScribe',
          'togetherRealtime',
        },
      );
      for (final entry in transcriptionProviderCatalog) {
        expect(entry.id.trim(), isNotEmpty);
        expect(entry.providerId.trim(), isNotEmpty);
        expect(entry.label.trim(), isNotEmpty);
        expect(entry.note.trim(), isNotEmpty);
        expect(
          entry.providerId,
          isIn(<String>[
            'openAi',
            'inference',
            'doubaoStream',
            'xfyunIat',
            'xfyunLfasr',
            'xfyunRtasr',
            'dashscopeParaformer',
            'dashscopeQwenAsr',
            'deepgramNova',
            'elevenLabsScribe',
            'togetherRealtime',
          ]),
        );
      }
      for (final entry in catalog.values) {
        final legacy = byId[entry.id];
        if (legacy == null) continue;
        expect(entry.baseUrl, legacy.baseUrl, reason: entry.id);
        expect(entry.model, legacy.model, reason: entry.id);
        expect(entry.mode, legacy.mode, reason: entry.id);
        expect(entry.protocol, legacy.protocol, reason: entry.id);
        expect(entry.language, legacy.language, reason: entry.id);
        expect(entry.options, legacy.options, reason: entry.id);
      }
      expect(catalog['doubao']!.providerId, 'doubaoStream');
      expect(
        catalog['doubao']!.options['resourceId'],
        'volc.seedasr.sauc.duration',
      );
      expect(catalog['xfyunIat']!.providerId, 'xfyunIat');
      expect(catalog['xfyunLfasr']!.providerId, 'xfyunLfasr');
      expect(catalog['xfyunLfasr']!.options['fileMode'], 'auto');
      expect(findAsrProviderPreset('doubao')?.providerId, 'doubaoStream');
      expect(findAsrProviderPreset('missing'), isNull);
    });

    test('cloud preset catalog entries assert every field exactly', () {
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
    });

    test('语言策略：OpenAI 预设清空（空串），其余预设保留用户输入（null）', () {
      final byId = {for (final preset in asrPresets) preset.id: preset};
      expect(
        byId['openai']!.language,
        '',
        reason: '该模型用 languages 数组，选 OpenAI 预设必须清空语言',
      );
      expect(byId['groq']!.language, isNull, reason: 'null = 保留用户当前输入，不得静默覆盖');
      expect(byId['local']!.language, isNull, reason: 'null = 保留用户当前输入，不得静默覆盖');
      expect(byId['whispercpp']!.language, isNull, reason: 'null = 保留用户当前输入，不得静默覆盖');
      expect(
        byId['siliconflow']!.language,
        '',
        reason: 'SiliconFlow minimal 字段档不发 language，选预设清空语言',
      );
      expect(byId['together']!.language, isNull);
      expect(byId['mistral']!.language, isNull);
      expect(byId['custom']!.language, isNull);
    });

    test('预设表与目录是纯数据：无文件/进程 I/O、不引用本地模型目录', () {
      for (final name in const [
        'transcription_presets.dart',
        'transcription_provider_catalog.dart',
      ]) {
        final file = File(p.join('lib', 'platform', name));
        expect(file.existsSync(), isTrue, reason: '预设文件必须存在于 lib/platform：$name');
        final lower = file.readAsStringSync().toLowerCase();
        for (final forbidden in const [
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
      // 地址只允许 http(s)：预设只描述 HTTP 服务；自定义预设由用户填写。
      for (final preset in asrPresets) {
        if (preset.baseUrl.isEmpty) {
          expect(preset.id, 'custom');
          continue;
        }
        expect(
          Uri.parse(preset.baseUrl).scheme,
          anyOf('http', 'https'),
          reason: '预设地址只允许 http(s)：${preset.baseUrl}',
        );
      }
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

  group('设置页：选预设只填表单', () {
    testWidgets('点预设只填表单：不联网、不写盘、不探测、不填 Key', (tester) async {
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      await _pumpSettings(tester);
      final healthBefore = AsrService.instance.health.value;

      await _tapPreset(tester, 'groq');

      expect(_fieldText(tester, _urlField), 'https://api.groq.com/openai');
      expect(_fieldText(tester, _modelField), 'whisper-large-v3-turbo');
      expect(_protocolSelection(tester), {AsrApiProtocol.openAi});
      expect(_modeSelection(tester), {AsrMode.batch});
      expect(
        _fieldText(tester, _apiKeyField),
        isEmpty,
        reason: '选预设不得替用户填 Key',
      );
      expect(
        await tester.runAsync(() => _settingsFile.exists()),
        isFalse,
        reason: '选预设不得写 asr_settings.json',
      );
      expect(server.requests, isEmpty, reason: '选预设不得联网');
      expect(
        AsrService.instance.health.value,
        healthBefore,
        reason: '选预设不得改变 health',
      );
      expect(
        AsrService.instance.health.value,
        AsrServiceHealth.unavailable,
        reason: '未配置态选预设仍是 unavailable（没有探测）',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('点 OpenAI 预设清空语言；Groq/本地预设保留用户已输入的语言', (tester) async {
      await _pumpSettings(tester);

      await _enterField(tester, _languageField, 'zh');
      await _tapPreset(tester, 'openai');
      expect(
        _fieldText(tester, _languageField),
        isEmpty,
        reason: 'OpenAI 预设必须清空语言（该模型用 languages 数组）',
      );

      await _enterField(tester, _languageField, 'zh');
      await _tapPreset(tester, 'groq');
      expect(
        _fieldText(tester, _languageField),
        'zh',
        reason: 'Groq 预设不得静默覆盖用户输入的语言',
      );

      await _tapPreset(tester, 'local');
      expect(
        _fieldText(tester, _languageField),
        'zh',
        reason: '本地预设不得静默覆盖用户输入的语言',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('点预设后仍可手改任意字段并保存：落盘的是手填值', (tester) async {
      await _pumpSettings(tester);
      await _tapPreset(tester, 'groq');

      // 预设只提供起点：地址/模型/语言/分块/超时全部手改回自定义值。
      await _enterField(tester, _urlField, 'http://127.0.0.1:8391');
      await _enterField(tester, _modelField, 'my-own-model');
      await _enterField(tester, _languageField, 'en');
      await _enterField(tester, _chunkField, '9');
      await _enterField(tester, _timeoutField, '20000');
      await _tapButton(tester, _saveButton);
      await _settleAsync(
        tester,
        () => find.text('已保存。').evaluate().isNotEmpty,
        reason: '手改后的配置保存完成',
      );

      final raw = (await tester.runAsync(() => _settingsFile.readAsString()))!;
      final json = jsonDecode(raw) as Map<String, dynamic>;
      expect(json['baseUrl'], 'http://127.0.0.1:8391', reason: '落盘必须是手填地址');
      expect(json['model'], 'my-own-model', reason: '落盘必须是手填模型');
      expect(json['language'], 'en');
      expect(json['chunkSeconds'], 9);
      expect(json['timeoutMs'], 20000);
      expect(json['mode'], 'batch', reason: '预设选的传输模式在保存后保留');
      expect(json['protocol'], 'openai', reason: 'OpenAI 兼容预设保存 protocol=openai');
      expect(
        raw,
        isNot(contains('whisper-large-v3-turbo')),
        reason: '不得把预设的模型名写回',
      );
      await _settleAndReanchorSaves(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'whisper.cpp 预设填入原生 /inference 与批量：保留语言、禁用模式选择，落盘 protocol=inference',
      (tester) async {
        await _pumpSettings(tester);

        await _enterField(tester, _languageField, 'zh');
        await _tapPreset(tester, 'whispercpp');

        expect(_fieldText(tester, _urlField), 'http://127.0.0.1:8080');
        expect(_fieldText(tester, _modelField), '');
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
          find.byKey(const ValueKey('settings-asr-protocol-hint')),
          findsOneWidget,
        );
        expect(
          _fieldText(tester, _languageField),
          'zh',
          reason: 'whisper.cpp 预设保留用户输入的语言',
        );
        expect(_fieldText(tester, _apiKeyField), isEmpty, reason: '预设不替用户填 Key');
        expect(
          find.byKey(const ValueKey('settings-asr-unsaved-hint')),
          findsOneWidget,
        );

        await _tapButton(tester, _saveButton);
        await _settleAsync(
          tester,
          () =>
              find.text('已保存。').evaluate().isNotEmpty &&
              AsrService.instance.settings.protocol == AsrApiProtocol.inference,
          reason: '原生预设保存完成',
        );
        final raw = (await tester.runAsync(() => _settingsFile.readAsString()))!;
        final json = jsonDecode(raw) as Map<String, dynamic>;
        expect(json['baseUrl'], 'http://127.0.0.1:8080');
        expect(json['protocol'], 'inference');
        expect(json['mode'], 'batch', reason: '即使原表单为自动，也强制落盘批量');
        expect(json['language'], 'zh');
        expect(json.containsKey('model'), isFalse, reason: '模型留空不落盘 model');
        expect(
          find.byKey(const ValueKey('settings-asr-unsaved-hint')),
          findsNothing,
          reason: '保存成功后未保存提示消失',
        );
        expect(
          tester
              .widget<SegmentedButton<AsrMode>>(find.byKey(_modeField))
              .onSelectionChanged,
          isNull,
          reason: '保存后原生协议仍锁定批量',
        );
        await _settleAndReanchorSaves(tester);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('设置页：发送测试音频', () {
    testWidgets(
      '实测按表单值只发一次 POST：multipart 含 file/model/language，WAV 为 1.5 s/16 kHz/mono',
      (tester) async {
        final server = (await tester.runAsync(FakeAsrServer.start))!;
        addTearDown(server.close);
        await _pumpSettings(tester);

        // 新地址 + 手填 Key：实测必须按表单现值工作，不要求先保存。
        await _enterField(tester, _urlField, server.baseUrl);
        await _enterField(tester, _modelField, 'my-form-model');
        await _enterField(tester, _languageField, 'zh');
        await _enterField(tester, _apiKeyField, 'form-key-7');
        await _tapButton(tester, _testButton);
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

        expect(server.batches, hasLength(1), reason: '实测只发一次上传');
        final upload = server.batches.single;
        expect(server.getPaths, isEmpty, reason: '实测不探测 /health 或 /v1/models');
        expect(server.sawStreamRequest, isFalse, reason: '实测只走批量端点，不握手流式');
        expect(server.transcriptionRequests, 1);
        expect(upload.method, 'POST');
        expect(upload.uri.path, '/v1/audio/transcriptions');
        expect(upload.fields['model'], 'my-form-model');
        expect(upload.fields['language'], 'zh');
        expect(upload.fields['response_format'], 'json');
        expect(upload.authorization, 'Bearer form-key-7');

        final wav = upload.wav;
        expect(wav, isNotNull, reason: 'multipart 必须有 file 段');
        expect(wav!.riff, 'RIFF');
        expect(wav.wave, 'WAVE');
        expect(wav.sampleRate, 16000);
        expect(wav.channels, 1);
        expect(wav.bitsPerSample, 16);
        expect(wav.dataLength, 48000, reason: '1.5 s × 16 kHz × 2 B');
        expect(wav.duration, const Duration(milliseconds: 1500));

        expect(
          await tester.runAsync(() => _settingsFile.exists()),
          isFalse,
          reason: '实测不得把表单值写盘',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '实测原生 /inference：切协议后只发一次 POST /inference，无 model、字段顺序固定',
      (tester) async {
        final server = (await tester.runAsync(FakeAsrServer.start))!;
        addTearDown(server.close);
        await _pumpSettings(tester);

        await _tapProtocol(tester, AsrApiProtocol.inference);
        await _enterField(tester, _urlField, server.baseUrl);
        await _enterField(tester, _modelField, 'my-form-model');
        await _enterField(tester, _languageField, 'zh');
        await _enterField(tester, _apiKeyField, 'form-native-7');
        await _tapButton(tester, _testButton);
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

        expect(server.openAiTranscriptionRequests, 0);
        expect(server.inferenceRequests, 1);
        expect(server.getPaths, isEmpty, reason: '实测不探测 /health 或 /v1/models');
        expect(server.sawStreamRequest, isFalse, reason: '原生实测不握手流式');
        final upload = server.batches.single;
        expect(upload.method, 'POST');
        expect(upload.uri.path, '/inference');
        expect(
          upload.parts.map((part) => part.name).toList(),
          ['file', 'response_format', 'language'],
          reason: '原生 multipart 顺序：file → response_format=json → language',
        );
        expect(
          upload.fields.containsKey('model'),
          isFalse,
          reason: '原生 /inference 不发送 model（即使表单里填过）',
        );
        expect(upload.fields['response_format'], 'json');
        expect(upload.fields['language'], 'zh');
        expect(upload.authorization, 'Bearer form-native-7');
        expect(upload.headers['transfer-encoding'], isNull);
        expect(upload.headers['content-length']?.single, isNotEmpty);
        final wav = upload.wav;
        expect(wav, isNotNull);
        expect(wav!.riff, 'RIFF');
        expect(wav.sampleRate, 16000);
        expect(wav.channels, 1);
        expect(wav.bitsPerSample, 16);
        expect(wav.dataLength, 48000, reason: '1.5 s × 16 kHz × 2 B');
        expect(
          await tester.runAsync(() => _settingsFile.exists()),
          isFalse,
          reason: '实测不得把表单值写盘',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('实测把当前协议透传给 controller', (tester) async {
      final gate = Completer<AsrTranscriptionTestResult>();
      final c = _PendingTestController(gate);
      await _pumpSettings(tester, controller: c);

      await _tapProtocol(tester, AsrApiProtocol.inference);
      await _tapButton(tester, _testButton);
      expect(c.testCalls, 1);
      expect(c.lastProtocol, AsrApiProtocol.inference);

      gate.complete(
        const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.success,
          message: '测试音频转写成功',
          text: '完成',
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('实测成功：结果面板显示服务返回文本', (tester) async {
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      server.transcriptionText = (_) => '合成音测试通过';
      await _pumpSettings(tester);

      await _enterField(tester, _urlField, server.baseUrl);
      await _enterField(tester, _apiKeyField, 'k-ok');
      await _tapButton(tester, _testButton);
      await _settleAsync(
        tester,
        () => find.byKey(_testResult).evaluate().isNotEmpty,
        reason: '结果面板出现',
      );

      expect(find.byKey(_testResult), findsOneWidget);
      expect(_resultPanelText(tester), contains('合成音测试通过'));
      expect(
        find.descendant(
          of: find.byKey(_testResult),
          matching: find.byType(SelectableText),
        ),
        findsOneWidget,
        reason: '成功结果用只读可选择的文本展示',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('200 但 text 为空：显示「服务返回 200，但没有可识别的文本」，不当作成功', (tester) async {
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      server.transcriptionText = (_) => '';
      await _pumpSettings(tester);

      await _enterField(tester, _urlField, server.baseUrl);
      await _enterField(tester, _apiKeyField, 'k-empty');
      await _tapButton(tester, _testButton);
      await _settleAsync(
        tester,
        () => find.byKey(_testResult).evaluate().isNotEmpty,
        reason: '结果面板出现',
      );

      expect(
        _resultPanelText(tester),
        contains('服务返回 200，但没有可识别的文本'),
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
      expect(tester.takeException(), isNull);
    });

    for (final status in const [400, 401, 404]) {
      testWidgets('实测失败 $status：给出可执行原因，且结果面板不回显响应体或 Key', (tester) async {
        final server = (await tester.runAsync(FakeAsrServer.start))!;
        addTearDown(server.close);
        server.transcriptionStatus = status;
        await _pumpSettings(tester);

        await _enterField(tester, _urlField, server.baseUrl);
        await _enterField(tester, _apiKeyField, 'sk-preset-test-281');
        await _tapButton(tester, _testButton);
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
        switch (status) {
          case 400:
            expect(panel, contains('模型'), reason: '400 要指向模型名/参数');
          case 401:
            expect(panel, contains('鉴权失败'));
          case 404:
            expect(panel, contains('/v1'), reason: '404 要提示地址不要带 /v1');
        }
        expect(server.transcriptionRequests, 1, reason: '失败不得自动重试');
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('实测进行中：保存/重检/实测三个按钮同时禁用，开关保持可点；结束后恢复', (tester) async {
      final server = (await tester.runAsync(FakeAsrServer.start))!;
      addTearDown(server.close);
      server.transcriptionDelay = const Duration(milliseconds: 400);
      // 已保存的配置让 health=stopped，「重新检查服务」按钮可见且可用。
      await tester.runAsync(
        () => _writeSettings(
          AsrSettings(
            enabled: false,
            baseUrl: server.baseUrl,
            mode: AsrMode.batch,
          ),
        ),
      );
      await _pumpSettings(tester);
      expect(
        find.byKey(_recheckButton),
        findsOneWidget,
        reason: 'stopped 且已配置时重检按钮必须可见（三按钮互斥的观察前提）',
      );
      expect(_onPressedOf(tester, _recheckButton), isNotNull);

      await _enterField(tester, _urlField, server.baseUrl);
      await _tapButton(tester, _testButton);

      expect(_onPressedOf(tester, _saveButton), isNull, reason: '实测进行中不得保存配置');
      expect(
        _onPressedOf(tester, _recheckButton),
        isNull,
        reason: '实测进行中不得再探测',
      );
      expect(_onPressedOf(tester, _testButton), isNull, reason: '实测进行中不得重入');
      expect(
        tester.widget<Switch>(_asrSwitch()).onChanged,
        isNotNull,
        reason: '开关只切 asrEnabled 生命周期，不在实测互斥范围',
      );

      await _settleAsync(
        tester,
        () => find.byKey(_testResult).evaluate().isNotEmpty,
        reason: '实测结束',
      );
      await tester.pump();
      expect(_onPressedOf(tester, _saveButton), isNotNull);
      expect(_onPressedOf(tester, _recheckButton), isNotNull);
      expect(_onPressedOf(tester, _testButton), isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('实测中的指示器在减弱动态效果时不再排帧', (tester) async {
      final gate = Completer<AsrTranscriptionTestResult>();
      final c = _PendingTestController(gate);
      await _pumpSettings(tester, controller: c, disableAnimations: true);

      await _tapButton(tester, _testButton);
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 100));

      expect(c.testCalls, 1);
      expect(find.text('正在实测…'), findsOneWidget);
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
      final gate = Completer<AsrTranscriptionTestResult>();
      final c = _PendingTestController(gate);
      await _pumpSettings(tester, controller: c);

      await _tapButton(tester, _testButton);
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 100));

      expect(c.testCalls, 1);
      expect(find.text('正在实测…'), findsOneWidget);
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

Future<RecorderController> _pumpSettings(
  WidgetTester tester, {
  RecorderController? controller,
  bool disableAnimations = false,
}) async {
  final c = controller ?? RecorderController(loadPersistedState: false);
  addTearDown(c.dispose);
  tester.view.physicalSize = const Size(720, 1800);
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

/// 让「发送测试音频」一直挂起，用来观察实测中的按钮与指示器；不联网。
class _PendingTestController extends RecorderController {
  _PendingTestController(this.gate) : super(loadPersistedState: false);

  final Completer<AsrTranscriptionTestResult> gate;
  int testCalls = 0;
  AsrApiProtocol? lastProtocol;

  @override
  Future<AsrSettings> loadAsrSettings() async => const AsrSettings();

  @override
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) {
    testCalls++;
    lastProtocol = profile.provider == AsrProviderIds.inference
        ? AsrApiProtocol.inference
        : AsrApiProtocol.openAi;
    return gate.future;
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrTranscription({
    required String baseUrl,
    required String model,
    required String language,
    required int timeoutMs,
    String? apiKey,
    AsrApiProtocol protocol = AsrApiProtocol.openAi,
  }) {
    testCalls++;
    lastProtocol = protocol;
    return gate.future;
  }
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
/// `_Future` schedules a listener added after completion in the zone where the
/// future was created; a save started inside a widget test's FakeAsync zone
/// would otherwise poison every later save in this file.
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

Future<void> _writeSettings(AsrSettings settings) async {
  await _settingsFile.parent.create(recursive: true);
  await _settingsFile.writeAsString(jsonEncode(settings.toJson()));
}

Key _presetKey(String id) => ValueKey('settings-asr-preset-$id');

Future<void> _tapPreset(WidgetTester tester, String id) async {
  final button = find.byKey(_presetKey(id));
  await tester.ensureVisible(button);
  await tester.pump();
  await tester.tap(button);
  await tester.pump();
}

Future<void> _tapButton(WidgetTester tester, Key key) async {
  final button = find.byKey(key);
  await tester.ensureVisible(button);
  await tester.pump();
  await tester.tap(button);
  await tester.pump();
}

Finder _textField(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

String _fieldText(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_textField(key)).controller!.text;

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

Future<void> _tapProtocol(
  WidgetTester tester,
  AsrApiProtocol protocol,
) async {
  final selector = find.byKey(_protocolField);
  await tester.ensureVisible(selector);
  await tester.pump();
  await tester.tap(
    find.descendant(of: selector, matching: find.text(protocol.label)),
  );
  await tester.pump();
}

VoidCallback? _onPressedOf(WidgetTester tester, Key key) =>
    tester.widget<ButtonStyleButton>(find.byKey(key)).onPressed;

Finder _asrSwitch() =>
    find.descendant(of: find.byKey(_asrGroup), matching: find.byType(Switch));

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
