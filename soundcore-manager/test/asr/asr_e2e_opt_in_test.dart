// ⑧ Opt-in 真服务集成测试（默认 skip）。
//
// 默认的 `flutter test` 绝不会联网：没有 ASR_E2E_URL 时整组用例被跳过。
// 需要验收真实服务（例如用户自建的 OpenAI 兼容 ASR）时显式运行：
//
//   ASR_E2E_URL=http://127.0.0.1:8390 \
//   ASR_E2E_KEY=sk-...            `# 可选：服务端启用鉴权时` \
//   ASR_E2E_EXPECT_TEXT=你好      `# 可选：覆盖默认中文断言语料` \
//   flutter test test/asr/asr_e2e_opt_in_test.dart
//
// 也可用 --dart-define=ASR_E2E_URL=... 传入 URL。音频由本地假 PcmTap
// （127.0.0.1 临时端口）提供：用 macOS `say -v Tingting` 合成一句确定的中文
// 语料，再经 `afconvert` 转成 48 kHz / PCM16 / mono。stream 与 batch 两条
// 路径都断言最终文本包含真实中文子串，不再只用音调。
//
// `AsrService.forTesting` 必须注入与 `applySettings` 闭环的
// settingsLoader/saver：probe/start 会重新 loadSettings()，默认 loader 返回
// 空配置会让 E2E 在第一次探测就失败。
//
// 等待全部是条件轮询（[waitUntil]），没有 sleep 赌时序。

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';

/// Default spoken corpus; ASR_E2E_EXPECT_TEXT can override the assertion.
const String _defaultChineseSentence = '今天天气不错，我们在测试录音豆的实时语音识别功能。';
const String _defaultChineseAssertion = '今天天气不错';

/// Settings loader/saver closed loop: `applySettings` writes here and the
/// service's later `probe`/`start` reloads the same values.
class _E2eSettings {
  AsrSettings value = const AsrSettings();

  Future<AsrSettings> load() async => value;

  Future<void> save(AsrSettings next) async => value = next;
}

Uint8List? _chineseClipCache;

/// Synthesizes the Chinese corpus once (deterministic 48 kHz PCM16 mono).
Future<Uint8List> _chineseClip() async {
  final cached = _chineseClipCache;
  if (cached != null) return cached;
  final dir = await Directory.systemTemp.createTemp('asr_e2e_audio_');
  try {
    final aiff = '${dir.path}/speech.aiff';
    final wav = '${dir.path}/speech.wav';
    final said = await Process.run('say', [
      '-v',
      'Tingting',
      '-o',
      aiff,
      _defaultChineseSentence,
    ]);
    if (said.exitCode != 0) {
      fail('say 合成中文语料失败（需要 Tingting 语音）：${said.stderr}');
    }
    final converted = await Process.run('afconvert', [
      '-f',
      'WAVE',
      '-d',
      'LEI16@48000',
      '-c',
      '1',
      aiff,
      wav,
    ]);
    if (converted.exitCode != 0) {
      fail('afconvert 转换 48k PCM 失败：${converted.stderr}');
    }
    final pcm = _wavPcm((await File(wav).readAsBytes()));
    if (pcm.length < 48000) {
      fail('合成音频过短（${pcm.length} 字节），无法覆盖一次 take');
    }
    _chineseClipCache = pcm;
    return pcm;
  } finally {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}

/// Extracts the `data` chunk from a RIFF/WAV file (afconvert may add chunks).
Uint8List _wavPcm(Uint8List wav) {
  var offset = 12;
  final data = ByteData.sublistView(wav);
  while (offset + 8 <= wav.length) {
    final id = String.fromCharCodes(wav.sublist(offset, offset + 4));
    final size = data.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    if (id == 'data') {
      return Uint8List.sublistView(wav, start, min(start + size, wav.length));
    }
    offset = start + size + (size & 1);
  }
  fail('afconvert 输出不是合法 WAV：找不到 data chunk');
}

String _env(String name) {
  final fromProcess = Platform.environment[name];
  if (fromProcess != null && fromProcess.trim().isNotEmpty) {
    return fromProcess.trim();
  }
  // 允许 `flutter test --dart-define=NAME=...`。
  return switch (name) {
    'ASR_E2E_URL' => const String.fromEnvironment('ASR_E2E_URL').trim(),
    'ASR_E2E_KEY' => const String.fromEnvironment('ASR_E2E_KEY').trim(),
    'ASR_E2E_EXPECT_TEXT' => const String.fromEnvironment(
      'ASR_E2E_EXPECT_TEXT',
    ).trim(),
    _ => '',
  };
}

void main() {
  final baseUrl = _env('ASR_E2E_URL');
  final apiKey = _env('ASR_E2E_KEY');
  final expectedText = _env('ASR_E2E_EXPECT_TEXT');
  final skip = baseUrl.isEmpty
      ? 'opt-in：未设置 ASR_E2E_URL（真实服务集成测试默认跳过）'
      : null;

  /// One real take with the synthesized Chinese corpus in [mode].
  Future<void> runChineseTake(AsrMode mode, int token) async {
    final tap = await FakePcmTap.start();
    addTearDown(tap.close);
    final settings = _E2eSettings();
    final service = AsrService.forTesting(
      settingsLoader: settings.load,
      settingsSaver: settings.save,
      secretStore: MemoryAsrSecretStore(),
      pcmPort: tap.port,
      tailDrain: const Duration(milliseconds: 100),
      finalTimeout: const Duration(seconds: 90),
      connectTimeout: const Duration(seconds: 10),
      logSink: (message) => stderr.writeln('[e2e] $message'),
    );
    addTearDown(service.dispose);

    final applied = await service.applySettings(
      AsrSettings(
        enabled: true,
        baseUrl: baseUrl,
        mode: mode,
        chunkSeconds: 4,
      ),
      apiKey: apiKey.isEmpty ? null : apiKey,
    );
    expect(applied.ok, isTrue, reason: applied.message);

    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      timeout: const Duration(seconds: 60),
      reason:
          '$mode 连接就绪（healthDetail: ${service.healthDetail.value}）',
    );

    const fileId = 77;
    final errors = <AsrEvent>[];
    final errorSub = service.events
        .where((event) => event.isError)
        .listen(errors.add);
    addTearDown(errorSub.cancel);
    final finalFuture = service.events
        .firstWhere((event) => event.isFinal && event.takeToken == token)
        .timeout(const Duration(seconds: 180));

    service.startTake(token, fileId: fileId);
    await tap.waitForClients(1, timeout: const Duration(seconds: 20));
    await tap.write(await _chineseClip());
    await tap.drainAndWaitForReconnect(timeout: const Duration(seconds: 20));
    service.stopTake(token);

    final event = await finalFuture;
    expect(event.takeToken, token);
    expect(
      errors,
      isEmpty,
      reason: '$mode 真实服务 E2E 不得出现 error：${errors.map((e) => e.code).toList()}',
    );
    final expected = expectedText.isEmpty
        ? _defaultChineseAssertion
        : expectedText;
    expect(
      event.text ?? '',
      contains(expected),
      reason: '$mode 必须返回真实中文转写（期望包含「$expected」，实际「${event.text}」）',
    );
  }

  group('ASR 真实服务 E2E（$baseUrl）', () {
    test('服务地址合法且探测可用（/health 或 /v1/models）', () async {
      expect(
        normalizedAsrBaseUrl(baseUrl),
        isNotNull,
        reason: 'ASR_E2E_URL 必须是 http/https（ws 会被规范化为 http）',
      );
      final settings = _E2eSettings();
      final service = AsrService.forTesting(
        settingsLoader: settings.load,
        settingsSaver: settings.save,
        secretStore: MemoryAsrSecretStore(),
        logSink: (message) => stderr.writeln('[e2e] $message'),
      );
      addTearDown(service.dispose);

      final applied = await service.applySettings(
        AsrSettings(
          enabled: true,
          baseUrl: baseUrl,
          mode: AsrMode.auto,
        ),
        apiKey: apiKey.isEmpty ? null : apiKey,
      );
      expect(applied.ok, isTrue, reason: applied.message);

      final availability = await service.probe();
      expect(
        availability.available,
        isTrue,
        reason: '真实服务探测失败：${availability.reason}',
      );
      expect(
        service.health.value,
        isIn(const [AsrServiceHealth.stopped, AsrServiceHealth.ready]),
      );
    }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

    test('一次完整 take：真实服务返回 final（auto：流式不可用则回落批量）', () async {
      final tap = await FakePcmTap.start();
      addTearDown(tap.close);
      final settings = _E2eSettings();
      final service = AsrService.forTesting(
        settingsLoader: settings.load,
        settingsSaver: settings.save,
        secretStore: MemoryAsrSecretStore(),
        pcmPort: tap.port,
        // 真实推理可能冷启动：给足 final 等待，但仍由事件驱动，不靠 sleep。
        tailDrain: const Duration(milliseconds: 100),
        finalTimeout: const Duration(seconds: 90),
        connectTimeout: const Duration(seconds: 8),
        logSink: (message) => stderr.writeln('[e2e] $message'),
      );
      addTearDown(service.dispose);

      final applied = await service.applySettings(
        AsrSettings(
          enabled: true,
          baseUrl: baseUrl,
          mode: AsrMode.auto,
          chunkSeconds: 4,
        ),
        apiKey: apiKey.isEmpty ? null : apiKey,
      );
      expect(applied.ok, isTrue, reason: applied.message);

      service.start();
      await waitUntil(
        () => service.health.value == AsrServiceHealth.ready,
        timeout: const Duration(seconds: 40),
        reason: '真实服务连接就绪（healthDetail: ${service.healthDetail.value}）',
      );

      const token = 7;
      const fileId = 42;
      final errors = <AsrEvent>[];
      final errorSub = service.events
          .where((event) => event.isError)
          .listen(errors.add);
      addTearDown(errorSub.cancel);
      final finalFuture = service.events
          .firstWhere((event) => event.isFinal && event.takeToken == token)
          .timeout(const Duration(seconds: 150));

      service.startTake(token, fileId: fileId);
      await tap.waitForClients(1, timeout: const Duration(seconds: 20));
      // 1.2 s 的确定性 PCM（48 kHz / PCM16 / mono）：够长以穿过批量分块。
      await tap.write(pcm16(1200, amplitude: 3000));
      await tap.drainAndWaitForReconnect(
        timeout: const Duration(seconds: 20),
      );
      service.stopTake(token);

      final event = await finalFuture;
      expect(event.isFinal, isTrue);
      expect(event.takeToken, token);
      expect(
        event.fileId == null || event.fileId == fileId,
        isTrue,
        reason: '服务回包里的 fileId 只能缺省或等于 App 的绑定',
      );
      expect(
        errors,
        isEmpty,
        reason: '真实服务 E2E 不得出现 error 事件：${errors.map((e) => e.code).toList()}',
      );
      if (expectedText.isNotEmpty) {
        expect(event.text ?? '', contains(expectedText));
      }
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

    test(
      'stream 模式：真实中文语音 → final 文本包含断言子串',
      () => runChineseTake(AsrMode.stream, 71),
      skip: skip,
      timeout: const Timeout(Duration(minutes: 4)),
    );

    test(
      'batch 模式：真实中文语音 → final 文本包含断言子串',
      () => runChineseTake(AsrMode.batch, 72),
      skip: skip,
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }, skip: skip);
}
