// ASR 配置 / 持久化 / 密钥存储的单元测试。
//
// 覆盖 ask 的 ⑤（未配置/关闭的可用性判定，服务侧那半）与 ⑥（Keychain /
// 容器 0600 文件 / 内存三层回退，全部注入 fake）：
//   * URL 归一化与端点推导（只认 http/https/ws/wss，禁 userInfo/query/fragment）；
//   * AsrSettings 的 fail-closed 解析、clamp、apiKeyRef 哨兵；
//   * asr_settings.json：损坏/缺失/错类型都不抛、不覆盖原字节、永不出现 API Key；
//   * Keychain：MethodChannel 全链路（probe/get/set/delete/-34018/超时）；
//   * 回退：Keychain 不可用 → App 容器内 0600 文件（原子写，重启免重填）；
//     容器文件也不可写 → 进程内存（明确日志，重启需重填）。
//
// 不接受「大概没写盘」这种说法：回退路径会把临时根目录整个递归扫一遍，
// 只允许白名单内的 0600 容器文件出现明文密钥。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/state/asr_settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';

const MethodChannel _keychainChannel = MethodChannel(
  KeychainAsrSecretStore.channelName,
);

/// `AsrSettingsStore` 的读与写都走 `AppPaths.documentsFile`（设置了
/// `debugFileOverride` 时两条路径都用覆盖文件），因此真实落盘路径必须用
/// per-file 根目录隔离，而不是逐个文件覆盖。
late AppTestRoot _root;
late File _settingsFile;
late File _keyFile;

/// Writes a valid settings JSON under the isolated root (the same file
/// [AsrSettingsStore.loadSettings] reads).
Future<void> _writeSettingsFile(AsrSettings settings) async {
  await _settingsFile.parent.create(recursive: true);
  await _settingsFile.writeAsString(jsonEncode(settings.toJson()));
}

/// Health + models answer for a reachable service; batch mode never opens a WS.
RecordingHttpClient _reachableClient() => RecordingHttpClient(
  onGet: (uri, bearer) async =>
      AsrHttpResult(statusCode: 200, body: utf8.encode('{}')),
);

/// Installs a mock `soundcore/keychain` channel and records every call.
class _KeychainHarness {
  final List<MethodCall> calls = <MethodCall>[];

  void install(Future<Object?> Function(MethodCall call) handler) {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_keychainChannel, (call) {
          calls.add(call);
          return handler(call);
        });
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_keychainChannel, null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_config_');
    _settingsFile = File(
      p.join(_root.root.path, AppPaths.appDirName, 'asr_settings.json'),
    );
    _keyFile = File(
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        FileAsrSecretStore.keyFileName,
      ),
    );
  });

  tearDownAll(() async {
    await AsrSettingsStore.debugDrainPendingWrites();
    AsrSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AsrSettingsStore.debugFileOverride = null;
    await AsrSettingsStore.debugDrainPendingWrites();
    for (final path in [
      _settingsFile.path,
      '${_settingsFile.path}.tmp',
      '${_settingsFile.path}.bak',
      _keyFile.path,
      '${_keyFile.path}.tmp',
      '${_keyFile.path}.probe',
    ]) {
      final entity = FileSystemEntity.typeSync(path, followLinks: false);
      if (entity == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      } else if (entity != FileSystemEntityType.notFound) {
        await File(path).delete();
      }
    }
  });

  group('AsrMode', () {
    test('wireName / label 与 parse 的 fail-closed 默认值', () {
      expect(AsrMode.auto.wireName, 'auto');
      expect(AsrMode.stream.wireName, 'stream');
      expect(AsrMode.batch.wireName, 'batch');
      expect(AsrMode.stream.label, '流式');
      expect(AsrMode.batch.label, '批量');

      expect(AsrMode.parse('stream'), AsrMode.stream);
      expect(AsrMode.parse(' BATCH '), AsrMode.batch);
      expect(AsrMode.parse('auto'), AsrMode.auto);
      for (final raw in <Object?>[null, 42, '', 'streem', <String>[]]) {
        expect(
          AsrMode.parse(raw),
          AsrMode.auto,
          reason: '未知/非字符串一律回 auto（$raw）',
        );
      }
    });
  });

  group('AsrApiProtocol', () {
    test('wireName / label 与 parse 的 fail-closed 默认值', () {
      expect(AsrApiProtocol.openAi.wireName, 'openai');
      expect(AsrApiProtocol.inference.wireName, 'inference');
      expect(AsrApiProtocol.openAi.label, 'OpenAI 兼容');
      expect(AsrApiProtocol.inference.label, '原生 /inference');

      expect(AsrApiProtocol.parse('inference'), AsrApiProtocol.inference);
      expect(AsrApiProtocol.parse(' INFERENCE '), AsrApiProtocol.inference);
      expect(AsrApiProtocol.parse('openai'), AsrApiProtocol.openAi);
      for (final raw in <Object?>[
        null,
        42,
        '',
        'native',
        'whisper',
        <String>[],
      ]) {
        expect(
          AsrApiProtocol.parse(raw),
          AsrApiProtocol.openAi,
          reason: '未知/非字符串一律回 openAi（$raw）',
        );
      }
    });
  });

  group('normalizedAsrBaseUrl', () {
    test('只接受 http/https/ws/wss，去尾部斜杠', () {
      expect(
        normalizedAsrBaseUrl(' http://127.0.0.1:8390/ '),
        'http://127.0.0.1:8390',
      );
      expect(
        normalizedAsrBaseUrl('https://asr.example.com/api/'),
        'https://asr.example.com/api',
      );
      expect(normalizedAsrBaseUrl('ws://host:1'), 'ws://host:1');
      expect(normalizedAsrBaseUrl('wss://host:2//'), 'wss://host:2');
    });

    test('拒绝空、无 host、带凭据、带 query/fragment、非 http 家族', () {
      for (final raw in <String>[
        '',
        '   ',
        'not a url',
        'ftp://127.0.0.1:1',
        'file:///tmp/x',
        'http:///nohost',
        'http://user:pass@127.0.0.1:8390',
        'http://127.0.0.1:8390/?api_key=sk-1',
        'http://127.0.0.1:8390/#frag',
      ]) {
        expect(
          normalizedAsrBaseUrl(raw),
          isNull,
          reason: '必须拒绝 "$raw"（凭据/query 会把 key 泄露到日志）',
        );
      }
    });
  });

  group('AsrEndpoint', () {
    test('http ↔ ws 互推与三个 HTTP 端点', () {
      final http = AsrEndpoint.tryParse('http://127.0.0.1:8390/')!;
      expect(http.httpBase, 'http://127.0.0.1:8390');
      expect(http.wsBase, 'ws://127.0.0.1:8390');
      expect(http.healthUri.toString(), 'http://127.0.0.1:8390/health');
      expect(http.modelsUri.toString(), 'http://127.0.0.1:8390/v1/models');
      expect(
        http.transcriptionsUri.toString(),
        'http://127.0.0.1:8390/v1/audio/transcriptions',
      );
      expect(http.inferenceUri.toString(), 'http://127.0.0.1:8390/inference');
      expect(
        http.batchUriFor(AsrApiProtocol.openAi).toString(),
        'http://127.0.0.1:8390/v1/audio/transcriptions',
      );
      expect(
        http.batchUriFor(AsrApiProtocol.inference).toString(),
        'http://127.0.0.1:8390/inference',
      );

      final ws = AsrEndpoint.tryParse('ws://127.0.0.1:9000')!;
      expect(
        ws.httpBase,
        'http://127.0.0.1:9000',
        reason: '用户只填 ws:// 时 HTTP 探测也要能推导',
      );
      expect(ws.wsBase, 'ws://127.0.0.1:9000');

      final secure = AsrEndpoint.tryParse('wss://asr.example.com')!;
      expect(secure.httpBase, 'https://asr.example.com');
      expect(secure.wsBase, 'wss://asr.example.com');

      expect(AsrEndpoint.tryParse('ftp://x'), isNull);
    });

    test('streamUri 固定 sample_rate=48000，model/language 留空则省略', () {
      final endpoint = AsrEndpoint.tryParse('http://127.0.0.1:8390')!;
      final bare = endpoint.streamUri(model: '', language: '  ');
      expect(bare.toString(), 'ws://127.0.0.1:8390/v1/stream?sample_rate=48000');

      final full = endpoint.streamUri(model: 'paraformer', language: 'zh');
      expect(full.queryParameters, {
        'sample_rate': '48000',
        'model': 'paraformer',
        'language': 'zh',
      });
      expect(full.path, '/v1/stream');
    });
  });

  group('AsrSettings', () {
    test('默认值：关闭、auto、6 s、15 s、无 URL', () {
      const settings = AsrSettings();
      expect(settings.enabled, isFalse);
      expect(settings.hasBaseUrl, isFalse);
      expect(settings.mode, AsrMode.auto);
      expect(settings.protocol, AsrApiProtocol.openAi);
      expect(settings.chunkSeconds, AsrSettings.defaultChunkSeconds);
      expect(settings.timeoutMs, AsrSettings.defaultTimeoutMs);
      expect(settings.timeout, const Duration(milliseconds: 15000));
      expect(settings.apiKeyRef, isNull);
    });

    test('toJson 只有已知字段，且结构上不存在存放密钥的键', () {
      const empty = AsrSettings();
      expect(empty.toJson().keys.toSet(), {
        'mode',
        'protocol',
        'chunkSeconds',
        'timeoutMs',
      });
      expect(empty.toJson()['protocol'], 'openai');

      const full = AsrSettings(
        enabled: true,
        baseUrl: ' http://127.0.0.1:8390 ',
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
        model: 'm',
        language: 'zh',
        mode: AsrMode.stream,
        protocol: AsrApiProtocol.inference,
        chunkSeconds: 9,
        timeoutMs: 4000,
      );
      final json = full.toJson();
      expect(json.keys.toSet(), {
        'enabled',
        'baseUrl',
        'apiKeyRef',
        'model',
        'language',
        'mode',
        'protocol',
        'chunkSeconds',
        'timeoutMs',
      });
      expect(json['protocol'], 'inference');
      expect(json['baseUrl'], 'http://127.0.0.1:8390');
      expect(
        json.keys,
        isNot(contains('apiKey')),
        reason: 'API Key 绝不进入设置 JSON（只留 apiKeyRef 指向后端）',
      );
    });

    test('fromJson fail-closed：非 map/错类型/越界都回默认值并 clamp', () {
      expect(AsrSettings.fromJson(null), const AsrSettings());
      expect(AsrSettings.fromJson('x'), const AsrSettings());
      expect(AsrSettings.fromJson(<Object>[]), const AsrSettings());

      final coerced = AsrSettings.fromJson({
        'enabled': 'true', // 只有 JSON true 才算开
        'baseUrl': 42,
        'apiKeyRef': '   ',
        'mode': 7,
        'chunkSeconds': 'x',
        'timeoutMs': <String>[],
      });
      expect(coerced.enabled, isFalse);
      expect(coerced.baseUrl, '');
      expect(coerced.apiKeyRef, isNull);
      expect(coerced.mode, AsrMode.auto);
      expect(coerced.protocol, AsrApiProtocol.openAi);
      expect(coerced.chunkSeconds, AsrSettings.defaultChunkSeconds);
      expect(coerced.timeoutMs, AsrSettings.defaultTimeoutMs);

      expect(
        AsrSettings.fromJson(const {'protocol': ' INFERENCE '}).protocol,
        AsrApiProtocol.inference,
      );
      expect(
        AsrSettings.fromJson(const {'protocol': 'unknown-protocol'}).protocol,
        AsrApiProtocol.openAi,
        reason: '未知协议一律 fail-closed 回 openAi',
      );
      expect(
        AsrSettings.fromJson(const {'protocol': 7}).protocol,
        AsrApiProtocol.openAi,
      );
      expect(
        AsrSettings.fromJson(const {'model': 'm', 'mode': 'batch'}).protocol,
        AsrApiProtocol.openAi,
        reason: '旧 asr_settings.json 没有 protocol 字段时回 openAi',
      );

      expect(
        AsrSettings.fromJson(const {'chunkSeconds': 0}).chunkSeconds,
        1,
      );
      expect(
        AsrSettings.fromJson(const {'chunkSeconds': 600}).chunkSeconds,
        60,
      );
      expect(AsrSettings.fromJson(const {'timeoutMs': 1}).timeoutMs, 1000);
      expect(
        AsrSettings.fromJson(const {'timeoutMs': 999999}).timeoutMs,
        120000,
      );
      expect(
        AsrSettings.fromJson(const {
          'apiKeyRef': ' old-plaintext ',
        }).apiKeyRef,
        'old-plaintext',
        reason: '只当作「后端名」读入；service 会拒绝未知后端，绝不回读明文',
      );
    });

    test('toJson/fromJson 往返等价', () {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefMemory,
        model: 'm',
        language: 'en',
        mode: AsrMode.batch,
        protocol: AsrApiProtocol.inference,
        chunkSeconds: 3,
        timeoutMs: 2000,
      );
      expect(AsrSettings.fromJson(jsonDecode(jsonEncode(settings.toJson()))),
          settings);
    });

    test('copyWith 的 apiKeyRef 哨兵：省略=保留，显式 null=清除', () {
      const settings = AsrSettings(apiKeyRef: AsrSettings.apiKeyRefKeychain);
      expect(settings.copyWith(model: 'm').apiKeyRef, 'keychain');
      expect(settings.copyWith(apiKeyRef: null).apiKeyRef, isNull);
      expect(
        settings.copyWith(chunkSeconds: 999).chunkSeconds,
        60,
        reason: 'copyWith 也 clamp',
      );
      expect(settings.copyWith(protocol: AsrApiProtocol.inference).protocol,
          AsrApiProtocol.inference);
      expect(
        settings.copyWith(protocol: AsrApiProtocol.inference).hashCode,
        isNot(settings.hashCode),
        reason: 'protocol 参与 equality/hashCode',
      );
      expect(
        settings.copyWith(protocol: AsrApiProtocol.inference),
        isNot(settings),
      );
    });
  });

  group('AsrSettingsStore（独立 AppPaths 根目录）', () {

    test('缺失文件 → 默认关闭', () async {
      expect(await AsrSettingsStore.loadSettings(), const AsrSettings());
      expect(await AsrSettingsStore.load(), isFalse);
    });

    test('损坏 JSON → 默认值，且原始字节保留不改写', () async {
      await _settingsFile.writeAsString('{broken json');
      expect(await AsrSettingsStore.loadSettings(), const AsrSettings());
      expect(
        await _settingsFile.readAsString(),
        '{broken json',
        reason: '损坏文件不得被覆盖（留给用户/诊断）',
      );
    });

    test('目录占位/非普通文件 → 默认值，不抛异常', () async {
      await Directory(_settingsFile.path).create(recursive: true);
      expect(await AsrSettingsStore.loadSettings(), const AsrSettings());
      await Directory(_settingsFile.path).delete(recursive: true);
    });

    test('saveSettings 原子写：无残留 .tmp、内容为合法 JSON 且无密钥', () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
        mode: AsrMode.stream,
        chunkSeconds: 5,
        timeoutMs: 3000,
      );
      await AsrSettingsStore.saveSettings(settings);
      await AsrSettingsStore.debugDrainPendingWrites();

      expect(await _settingsFile.exists(), isTrue);
      expect(
        await File('${_settingsFile.path}.tmp').exists(),
        isFalse,
        reason: '原子写用 tmp+rename，结束时不得残留 tmp',
      );
      final text = await _settingsFile.readAsString();
      expect(jsonDecode(text), settings.toJson());
      expect(
        (jsonDecode(text) as Map).keys.toSet(),
        settings.toJson().keys.toSet(),
        reason: '序列化字段与 toJson 一致，不存在额外的密钥字段',
      );
      expect(
        (jsonDecode(text) as Map).containsKey('apiKey'),
        isFalse,
        reason: 'JSON 无 apiKey 明文字段（apiKeyRef 只是后端标记）',
      );
      expect(await AsrSettingsStore.loadSettings(), settings);
    });

    test('save(bool) 保留其它字段（兼容旧调用）', () async {
      const settings = AsrSettings(
        baseUrl: 'http://127.0.0.1:8390',
        model: 'm',
        mode: AsrMode.batch,
        chunkSeconds: 2,
      );
      await AsrSettingsStore.saveSettings(settings);
      await AsrSettingsStore.save(true);
      await AsrSettingsStore.debugDrainPendingWrites();

      final loaded = await AsrSettingsStore.loadSettings();
      expect(loaded.enabled, isTrue);
      expect(loaded.baseUrl, 'http://127.0.0.1:8390');
      expect(loaded.model, 'm');
      expect(loaded.mode, AsrMode.batch);
      expect(loaded.chunkSeconds, 2);
    });

    test('saveSettings 与 loadSettings 共用 debugFileOverride', () async {
      final override = File(
        p.join(_root.root.path, 'override', 'asr_settings.json'),
      );
      await override.parent.create(recursive: true);
      AsrSettingsStore.debugFileOverride = override;
      try {
        const settings = AsrSettings(
          enabled: true,
          baseUrl: 'http://127.0.0.1:9100',
          model: 'm',
          mode: AsrMode.batch,
          chunkSeconds: 2,
        );
        await AsrSettingsStore.saveSettings(settings);
        await AsrSettingsStore.debugDrainPendingWrites();

        expect(
          await override.exists(),
          isTrue,
          reason: '设置了覆盖文件时，保存必须写到与读取相同的路径',
        );
        expect(jsonDecode(await override.readAsString()), settings.toJson());
        expect(
          await File('${override.path}.tmp').exists(),
          isFalse,
          reason: '原子写结束后不得残留 tmp',
        );
        expect(
          await _settingsFile.exists(),
          isFalse,
          reason: '有覆盖文件时不得再写真实的 documents 路径（会污染容器/其它用例）',
        );
        expect(await AsrSettingsStore.loadSettings(), settings);
      } finally {
        AsrSettingsStore.debugFileOverride = null;
      }
    });
  });

  group('AsrSecretStore', () {
    test('MemoryAsrSecretStore：读/写/删、空值不写', () async {
      final store = MemoryAsrSecretStore();
      expect(await store.read(), isNull);
      expect(await store.write(''), isFalse, reason: '空密钥不写入');
      expect(await store.write('sk-1'), isTrue);
      expect(await store.read(), 'sk-1');
      expect(store.hasSecret, isTrue);
      await store.delete();
      expect(await store.read(), isNull);
      expect(await store.probe(), isA<AsrSecretProbe>());
      expect((await store.probe()).available, isTrue);
    });

    test('FileAsrSecretStore：原子写 0600、读回、删除，不残留 .tmp/.probe', () async {
      final store = FileAsrSecretStore();
      expect(store.backend, AsrSecretBackend.file);
      expect((await store.probe()).available, isTrue, reason: '测试根目录可写');
      expect(await store.write('sk-container-2'), isTrue);
      expect(
        (await _keyFile.stat()).mode & 0x1FF,
        0x180,
        reason: '写盘后必须是 0600',
      );
      expect(await File('${_keyFile.path}.tmp').exists(), isFalse);
      expect(await File('${_keyFile.path}.probe').exists(), isFalse);
      expect(await FileAsrSecretStore().read(), 'sk-container-2');
      // 覆盖写也是原子替换，不拼接/不截断。
      expect(await store.write('sk-container-3'), isTrue);
      expect(await store.read(), 'sk-container-3');
      await store.delete();
      expect(await _keyFile.exists(), isFalse);
      expect(await store.read(), isNull);
    });

    test('FileAsrSecretStore.probe：并发探测各自用独立临时文件，不互相删除', () async {
      final store = FileAsrSecretStore();
      expect(await store.write('sk-probe-keep'), isTrue);

      // 并发 probe：共用一个固定临时文件名时，先完成的一方会删掉另一方正在
      // stat 的文件，把「容器可写」误判成「无法设置为 0600」。
      final probes = await Future.wait(List.generate(8, (_) => store.probe()));
      final unavailable = probes
          .where((probe) => !probe.available)
          .map((probe) => probe.reason)
          .toList();
      expect(unavailable, isEmpty, reason: '并发探测必须全部可用：$unavailable');
      expect(
        await store.read(),
        'sk-probe-keep',
        reason: '探测不得删除或改写已保存的密钥文件',
      );

      final leftovers = await _keyFile.parent
          .list()
          .where((entity) => p.basename(entity.path).contains('.probe'))
          .toList();
      expect(leftovers, isEmpty, reason: '每次探测结束时必须删掉自己的临时文件');
      await store.delete();
    });

    test('FileAsrSecretStore.write：明文出现时就已经是 0600，没有 0644 暴露窗口', () async {
      final store = FileAsrSecretStore();
      final secret = 'sk-live-${'x' * (2 << 20)}';
      final parent = _keyFile.parent;
      final observed = <String>[];

      // 旁观者：任何以密钥文件名开头的临时条目一旦出现，立刻读它的权限位；
      // 只要里面已经有明文而权限不是 0600，就记录为一次暴露。
      var stop = false;
      final watcher = () async {
        while (!stop) {
          try {
            await for (final entity in parent.list(followLinks: false)) {
              final name = p.basename(entity.path);
              if (!name.contains(FileAsrSecretStore.keyFileName)) continue;
              if (entity.path == _keyFile.path) continue;
              if (entity is! File) continue;
              final mode = (await entity.stat()).mode & 0x1FF;
              if (mode == FileAsrSecretStore.ownerReadWriteMode) continue;
              final text = await entity.readAsString();
              if (text.isNotEmpty) {
                observed.add('mode=${mode.toRadixString(8)} chars=${text.length}');
              }
            }
          } catch (_) {
            // 临时文件可能在使用中途被 rename/删除。
          }
          await Future<void>.delayed(Duration.zero);
        }
      }();

      final written = await store.write(secret);
      stop = true;
      await watcher;

      expect(written, isTrue);
      expect(
        observed,
        isEmpty,
        reason: '明文从落盘的第一刻起就必须只存在于 0600 文件里（不能先按默认 0644 写再 chmod）',
      );
      expect(
        (await _keyFile.stat()).mode & 0x1FF,
        FileAsrSecretStore.ownerReadWriteMode,
      );
      expect(await _keyFile.readAsString(), secret);
      final leftovers = await parent
          .list()
          .where(
            (entity) =>
                p.basename(entity.path).contains(FileAsrSecretStore.keyFileName) &&
                entity.path != _keyFile.path,
          )
          .toList();
      expect(leftovers, isEmpty, reason: '写入成功后不得残留临时文件');
      await store.delete();
    });

    test('FileAsrSecretStore.write：目标不可替换时返回 false 且不留明文临时文件', () async {
      // 目标路径被目录占住：tmp→rename 必然失败。
      await Directory(_keyFile.path).create(recursive: true);
      final store = FileAsrSecretStore();

      expect(await store.write('sk-should-not-persist'), isFalse);

      final leftovers = await _keyFile.parent
          .list()
          .where(
            (entity) =>
                p.basename(entity.path).contains(FileAsrSecretStore.keyFileName) &&
                entity.path != _keyFile.path,
          )
          .toList();
      expect(leftovers, isEmpty, reason: '失败的写入不得把明文留在临时文件里');
      await Directory(_keyFile.path).delete(recursive: true);
    });

    test('AsrSecretProbe：-34018 识别为缺 entitlement', () {
      const probe = AsrSecretProbe.unavailable('missing entitlement', status: -34018);
      expect(probe.available, isFalse);
      expect(probe.isMissingEntitlement, isTrue);
      expect(
        const AsrSecretProbe.unavailable('other', status: -25300)
            .isMissingEntitlement,
        isFalse,
      );
      expect(const AsrSecretProbe.available().isMissingEntitlement, isFalse);
    });

    test('resolveAsrSecretStore：override 优先并被 probe 一次', () async {
      final store = RecordingSecretStore(
        backendValue: AsrSecretBackend.memory,
        probeResult: const AsrSecretProbe.available(),
      );
      final resolved = await resolveAsrSecretStore(override: store);
      expect(identical(resolved, store), isTrue);
      expect(store.probeCalls, 1);
    });

    test('resolveAsrSecretStore：override 不可用仍返回它（调用方自己 fail-closed）', () async {
      final logs = <String>[];
      final store = RecordingSecretStore(
        probeResult: const AsrSecretProbe.unavailable('nope'),
      );
      final resolved = await resolveAsrSecretStore(
        override: store,
        log: logs.add,
      );
      expect(identical(resolved, store), isTrue);
      expect(logs.single, contains('unavailable'));
    });
  });

  group('Keychain（MethodChannel 注入 fake）', () {
    final calls = <MethodCall>[];
    Future<Object?> Function(MethodCall call)? handler;

    void install(Future<Object?> Function(MethodCall call) next) {
      handler = next;
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_keychainChannel, (call) {
            calls.add(call);
            return handler!(call);
          });
    }

    tearDown(() {
      handler = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_keychainChannel, null);
    });

    test('probe 可用 → keychain 后端；get/set/delete 全链路', () async {
      String? stored;
      install((call) async {
        switch (call.method) {
          case 'probe':
            return <String, Object?>{'available': true, 'status': 0};
          case 'get':
            return stored;
          case 'set':
            stored = (call.arguments as Map)['value'] as String;
            return true;
          case 'delete':
            stored = null;
            return null;
        }
        return null;
      });

      final store = KeychainAsrSecretStore(channel: _keychainChannel);
      expect(store.backend, AsrSecretBackend.keychain);
      final probe = await store.probe();
      expect(probe.available, isTrue);
      expect(probe.status, 0);

      expect(await store.read(), isNull);
      expect(await store.write('sk-kc-1'), isTrue);
      expect(await store.read(), 'sk-kc-1');
      expect(stored, 'sk-kc-1', reason: '密钥只经 MethodChannel 交给 Swift 侧');
      await store.delete();
      expect(stored, isNull);
      expect(
        calls.map((call) => call.method),
        ['probe', 'get', 'set', 'get', 'delete'],
      );
    });

    test('-34018（沙箱缺 entitlement）→ 不可用并带 OSStatus', () async {
      install((call) async {
        if (call.method == 'probe') {
          throw PlatformException(
            code: 'keychain_probe_failed',
            message: 'errSecMissingEntitlement',
            details: -34018,
          );
        }
        return null;
      });
      final probe = await KeychainAsrSecretStore(
        channel: _keychainChannel,
      ).probe();
      expect(probe.available, isFalse);
      expect(probe.status, -34018);
      expect(probe.isMissingEntitlement, isTrue);
      expect(probe.reason, contains('errSecMissingEntitlement'));
    });

    test('probe 返回 available=false + status → 不可用（不抛）', () async {
      install((call) async => <String, Object?>{
        'available': false,
        'status': -25300,
        'message': 'item not found',
      });
      final probe = await KeychainAsrSecretStore(
        channel: _keychainChannel,
      ).probe();
      expect(probe.available, isFalse);
      expect(probe.status, -25300);
      expect(probe.reason, 'item not found');
    });

    test('get/set 的 PlatformException 与超时全部 fail-closed 为 null/false', () async {
      install((call) async {
        if (call.method == 'get') {
          throw PlatformException(code: 'keychain_get_failed');
        }
        if (call.method == 'set') {
          throw PlatformException(code: 'keychain_set_failed');
        }
        return null;
      });
      final store = KeychainAsrSecretStore(channel: _keychainChannel);
      expect(await store.read(), isNull);
      expect(await store.write('sk'), isFalse);

      // 永不响应的通道 → 注入的 probeTimeout 生效（不依赖真实 3 s）。
      install((call) => Completer<Object?>().future);
      final slow = KeychainAsrSecretStore(
        channel: _keychainChannel,
        probeTimeout: const Duration(milliseconds: 60),
      );
      final probe = await slow.probe();
      expect(probe.available, isFalse);
      expect(probe.reason, contains('Keychain 探测超时'));
      expect(await slow.read(), isNull);
      expect(await slow.write('sk'), isFalse);
    });

    test('resolveAsrSecretStore：Keychain 可用 → keychain；-34018 → 容器内 0600 文件 + 明确日志',
        () async {
      install((call) async => <String, Object?>{'available': true});
      final resolved = await resolveAsrSecretStore(
        keychainChannel: _keychainChannel,
      );
      expect(resolved.backend, AsrSecretBackend.keychain);

      install((call) async {
        throw PlatformException(
          code: 'keychain_probe_failed',
          details: -34018,
        );
      });
      final logs = <String>[];
      final fallback = await resolveAsrSecretStore(
        keychainChannel: _keychainChannel,
        log: logs.add,
      );
      expect(
        fallback.backend,
        AsrSecretBackend.file,
        reason: 'Keychain 不可用 → App 容器内 0600 文件，重启后无需重填',
      );
      expect(logs.single, contains('-34018'));
      expect(logs.single, contains('0600'));
      expect(
        logs.single,
        contains('重启后无需重新填写'),
        reason: '用户必须被告知密钥已持久化到容器内',
      );

      // 落点确实在 App 容器内、权限 0600，且新实例（模拟重启）读得回。
      expect(await fallback.write('sk-container-1'), isTrue);
      expect(await _keyFile.readAsString(), 'sk-container-1');
      expect(
        (await _keyFile.stat()).mode & 0x1FF,
        0x180,
        reason: '容器内密钥文件必须是 0600（仅当前用户可读写）',
      );
      final afterRestart = await resolveAsrSecretStore(
        keychainChannel: _keychainChannel,
        log: logs.add,
      );
      expect(afterRestart.backend, AsrSecretBackend.file);
      expect(await afterRestart.read(), 'sk-container-1');
    });

    test('容器文件也不可写 → 最后回落内存并说明原因', () async {
      install((call) async {
        throw PlatformException(
          code: 'keychain_probe_failed',
          details: -34018,
        );
      });
      // 父路径是普通文件 → 容器内文件探测必失败（不依赖真实权限/平台）。
      final blocker = File(p.join(_root.root.path, 'asr-key-blocker'));
      await blocker.writeAsString('not a directory');
      addTearDown(() async {
        if (await blocker.exists()) await blocker.delete();
      });
      final logs = <String>[];
      final resolved = await resolveAsrSecretStore(
        keychainChannel: _keychainChannel,
        log: logs.add,
        fileStore: FileAsrSecretStore(
          fileResolver: () async =>
              File(p.join(blocker.path, FileAsrSecretStore.keyFileName)),
        ),
      );
      expect(resolved.backend, AsrSecretBackend.memory);
      expect(logs.single, contains('-34018'));
      expect(logs.single, contains('容器内 0600 文件也不可用'));
      expect(logs.single, contains('重启后需重新填写'));
    });
  });

  group('密钥落点（服务级，注入 fake）', () {

    test('Keychain 路径：key 只进 Keychain，JSON 无 key，重启后仍能读回并带 Bearer', () async {
      String? stored;
      final channel = MethodChannel(KeychainAsrSecretStore.channelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'probe':
                return <String, Object?>{'available': true};
              case 'get':
                return stored;
              case 'set':
                stored = (call.arguments as Map)['value'] as String;
                return true;
              case 'delete':
                stored = null;
                return null;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      final client = RecordingHttpClient(
        onGet: (uri, bearer) async => AsrHttpResult(
          statusCode: 200,
          body: utf8.encode('{}'),
        ),
      );
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: KeychainAsrSecretStore(channel: channel),
        httpClient: client,
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final applied = await service.applySettings(
        const AsrSettings(
          enabled: true,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
        apiKey: 'sk-keychain-secret-9',
      );
      expect(applied.ok, isTrue);
      expect(applied.backend, AsrSecretBackend.keychain);
      expect(applied.settings.apiKeyRef, AsrSettings.apiKeyRefKeychain);
      expect(applied.message, contains('API Key 已存入 Keychain'));
      expect(stored, 'sk-keychain-secret-9');

      await AsrSettingsStore.debugDrainPendingWrites();
      final text = await _settingsFile.readAsString();
      expect(
        text,
        isNot(contains('sk-keychain-secret-9')),
        reason: 'asr_settings.json 永不包含 API Key',
      );
      expect(jsonDecode(text)['apiKeyRef'], 'keychain');

      // 模拟重启：新 service 从同一 Keychain 读回 key 并用于探测。
      final restarted = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: KeychainAsrSecretStore(channel: channel),
        httpClient: client,
        logSink: (_) {},
      );
      addTearDown(restarted.dispose);
      final availability = await restarted.probe();
      expect(availability.available, isTrue);
      expect(
        client.gets.every((g) => g.bearer == 'sk-keychain-secret-9'),
        isTrue,
        reason: '重启后 key 从 Keychain 读回，只走 Authorization: Bearer',
      );
      expect(
        client.gets.first.uri.toString(),
        'http://127.0.0.1:8390/health',
        reason: '探测先打 /health',
      );
      expect(
        client.gets.every(
          (g) => !g.uri.toString().contains('sk-keychain-secret-9'),
        ),
        isTrue,
        reason: 'key 绝不进 query string',
      );
    });

    test('Keychain 不可用（-34018）：Key 落到容器内 0600 文件，JSON 无 key，重启可读回',
        () async {
      final channel = MethodChannel(KeychainAsrSecretStore.channelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'probe') {
              throw PlatformException(
                code: 'keychain_probe_failed',
                details: -34018,
              );
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      const secret = 'sk-container-only-7';
      final logs = <String>[];
      final client = RecordingHttpClient(
        onGet: (uri, bearer) async =>
            AsrHttpResult(statusCode: 200, body: utf8.encode('{}')),
      );
      final resolved = await resolveAsrSecretStore(
        keychainChannel: channel,
        log: logs.add,
      );
      expect(resolved.backend, AsrSecretBackend.file);

      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: resolved,
        httpClient: client,
        logSink: logs.add,
      );
      addTearDown(service.dispose);

      final applied = await service.applySettings(
        const AsrSettings(
          enabled: true,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
        apiKey: secret,
      );
      expect(applied.ok, isTrue);
      expect(applied.backend, AsrSecretBackend.file);
      expect(applied.settings.apiKeyRef, AsrSettings.apiKeyRefFile);
      expect(applied.message, contains('0600'));
      expect(applied.message, contains('重启后无需重新填写'));

      await AsrSettingsStore.debugDrainPendingWrites();
      final documented = await _settingsFile.readAsString();
      expect(documented, isNot(contains(secret)));
      expect(jsonDecode(documented)['apiKeyRef'], 'file0600');

      // 容器内 0600 文件是唯一允许出现明文密钥的落点。
      expect(await _keyFile.readAsString(), secret);
      expect(
        (await _keyFile.stat()).mode & 0x1FF,
        0x180,
        reason: '容器内密钥文件必须是 0600',
      );
      final offenders = <String>[];
      await for (final entity in _root.root.list(recursive: true)) {
        if (entity is! File || entity.path == _keyFile.path) continue;
        final bytes = await entity.readAsBytes();
        if (latin1.decode(bytes, allowInvalid: true).contains(secret)) {
          offenders.add(entity.path);
        }
      }
      expect(
        offenders,
        isEmpty,
        reason: '除 0600 容器文件外不得出现明文密钥（$offenders）',
      );

      // 文件密钥仍可用（本次运行内），且只走 Bearer。
      expect((await service.probe()).available, isTrue);
      expect(client.gets.last.bearer, secret);

      // 模拟重启：新的 file store 从同一容器文件读回，不再要求重填。
      final restarted = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: FileAsrSecretStore(),
        httpClient: client,
        logSink: (_) {},
      );
      addTearDown(restarted.dispose);
      final availability = await restarted.probe();
      expect(availability.available, isTrue);
      expect(
        restarted.health.value,
        isNot(AsrServiceHealth.unavailable),
        reason: '容器文件持久化后重启无需重填',
      );
      expect(client.gets.last.bearer, secret);
    });

    test('clearKey：删除后端密钥并把 apiKeyRef 清空', () async {
      final store = RecordingSecretStore(
        initial: 'sk-old',
        writeResult: true,
      );
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: store,
        httpClient: RecordingHttpClient(
          onGet: (uri, bearer) async =>
              AsrHttpResult(statusCode: 200, body: utf8.encode('{}')),
        ),
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final applied = await service.applySettings(
        const AsrSettings(baseUrl: 'http://127.0.0.1:8390'),
        clearKey: true,
      );
      expect(applied.ok, isTrue);
      expect(store.deleteCalls, 1);
      expect(applied.settings.apiKeyRef, isNull);

      await AsrSettingsStore.debugDrainPendingWrites();
      expect(
        jsonDecode(await _settingsFile.readAsString()).containsKey('apiKeyRef'),
        isFalse,
        reason: '清除后 JSON 不再保留 apiKeyRef',
      );
    });

    test('未知/遗留 apiKeyRef：拒绝回读明文，直接判配置错误', () async {
      await _settingsFile.writeAsString(
        jsonEncode(
          const AsrSettings(
            enabled: true,
            baseUrl: 'http://127.0.0.1:8390',
            apiKeyRef: 'file:v1',
            mode: AsrMode.batch,
          ).toJson(),
        ),
      );
      final client = RecordingHttpClient();
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: MemoryAsrSecretStore(),
        httpClient: client,
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final availability = await service.probe();
      expect(availability.available, isFalse);
      expect(availability.reason, contains('不支持的 API Key 存储'));
      expect(
        client.gets,
        isEmpty,
        reason: '未知后端绝不发网络请求（更不会回退去读明文设置）',
      );
    });
  });

  group('AsrSettingsStore 写盘失败', () {
    test('saveSettings 写盘失败抛出异常，旧文件字节保持不变', () async {
      const oldSettings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(oldSettings);
      final oldBytes = await _settingsFile.readAsBytes();

      // 把原子写的临时路径变成目录：writeAsString 必定失败，且不会先截断
      // 旧文件（旧文件只在 rename 时被替换）。
      final blocker = Directory('${_settingsFile.path}.tmp');
      await blocker.create(recursive: true);
      addTearDown(() async {
        if (await blocker.exists()) await blocker.delete(recursive: true);
      });

      await expectLater(
        AsrSettingsStore.saveSettings(
          oldSettings.copyWith(baseUrl: 'http://127.0.0.1:8391'),
        ),
        throwsA(isA<FileSystemException>()),
        reason: '写盘失败必须传播给调用方，不能被吞成「已保存」',
      );

      expect(
        await _settingsFile.readAsBytes(),
        oldBytes,
        reason: '保存失败不得改动旧 asr_settings.json',
      );
      expect(await AsrSettingsStore.loadSettings(), oldSettings);
    });

    test('一次保存失败后，下一次保存仍能成功（串行链不卡死）', () async {
      const oldSettings = AsrSettings(
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(oldSettings);
      final blocker = Directory('${_settingsFile.path}.tmp');
      await blocker.create(recursive: true);
      addTearDown(() async {
        if (await blocker.exists()) await blocker.delete(recursive: true);
      });

      await expectLater(
        AsrSettingsStore.saveSettings(oldSettings.copyWith(enabled: true)),
        throwsA(isA<FileSystemException>()),
      );
      await blocker.delete(recursive: true);

      final next = oldSettings.copyWith(enabled: true, model: 'after-failure');
      await AsrSettingsStore.saveSettings(next);
      await AsrSettingsStore.debugDrainPendingWrites();

      expect(
        await AsrSettingsStore.loadSettings(),
        next,
        reason: '一次失败不得污染后续保存队列',
      );
      expect(await File('${_settingsFile.path}.tmp').exists(), isFalse);
    });
  });

  group('applySettings 保存失败（真实 AsrSettingsStore）', () {
    test('写盘失败 → ok=false，内存配置/旧 JSON 不变，重试成功', () async {
      const initial = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        model: 'before',
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(initial);
      final oldBytes = await _settingsFile.readAsBytes();
      final logs = <String>[];
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: RecordingSecretStore(),
        httpClient: _reachableClient(),
        logSink: logs.add,
      );
      addTearDown(service.dispose);
      await service.loadSettings();
      expect(service.settings, initial);

      final blocker = Directory('${_settingsFile.path}.tmp');
      await blocker.create(recursive: true);
      addTearDown(() async {
        if (await blocker.exists()) await blocker.delete(recursive: true);
      });

      const candidate = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390/v2',
        model: 'after',
        mode: AsrMode.batch,
      );
      final failed = await service.applySettings(candidate);
      expect(failed.ok, isFalse);
      expect(failed.message, contains('配置保存失败'));
      expect(failed.settings, initial);
      expect(service.settings, initial, reason: '保存失败不得提交 _settings');
      expect(await _settingsFile.readAsBytes(), oldBytes);
      expect(
        logs.where((line) => line.contains('settings save failed')),
        isNotEmpty,
        reason: '失败必须进 ASR 日志',
      );

      await blocker.delete(recursive: true);
      final retried = await service.applySettings(candidate);
      expect(retried.ok, isTrue, reason: '一次失败不得卡死下一次保存');
      expect(service.settings.baseUrl, 'http://127.0.0.1:8390/v2');
      expect(service.settings.model, 'after');
      expect(await AsrSettingsStore.loadSettings(), service.settings);
    });

    test('带 API Key 保存失败：Key 后端未动、配置不提交，文案/日志/JSON 不含 Key',
        () async {
      const initial = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(initial);
      final oldBytes = await _settingsFile.readAsBytes();
      final logs = <String>[];
      final store = RecordingSecretStore();
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        secretStore: store,
        httpClient: _reachableClient(),
        logSink: logs.add,
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final blocker = Directory('${_settingsFile.path}.tmp');
      await blocker.create(recursive: true);
      addTearDown(() async {
        if (await blocker.exists()) await blocker.delete(recursive: true);
      });

      const secret = 'sk-partial-save-7';
      const candidate = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        mode: AsrMode.batch,
      );
      final failed = await service.applySettings(candidate, apiKey: secret);
      expect(failed.ok, isFalse);
      expect(failed.message, contains('配置保存失败'));
      expect(failed.message, contains('请重试'));
      expect(
        failed.message,
        isNot(contains('已写入')),
        reason: 'journal 语义下设置写失败时 Key 后端从未被触碰，文案不得声称已写入',
      );
      expect(
        failed.message,
        isNot(contains('已恢复')),
        reason: 'journal 语义下没有旧 Key 回滚，文案不得声称已恢复',
      );
      expect(failed.message, isNot(contains(secret)));
      expect(
        store.writeCalls,
        0,
        reason: '设置文件先落盘；写盘失败时不得写入 Key',
      );
      expect(
        store.secret,
        isNull,
        reason: 'Key 后端必须完全未动；旧后端原本没有 Key',
      );
      expect(
        store.deleteCalls,
        0,
        reason: 'journal 语义下失败路径不存在回滚删除',
      );
      expect(failed.settings.apiKeyRef, isNull);
      expect(
        service.settings.apiKeyRef,
        isNull,
        reason: '配置保存失败不得提交 apiKeyRef',
      );
      expect(
        await _settingsFile.readAsBytes(),
        oldBytes,
        reason: '保存失败不得改动旧 asr_settings.json',
      );
      expect(await _settingsFile.readAsString(), isNot(contains(secret)));
      expect(
        (jsonDecode(await _settingsFile.readAsString()) as Map)
            .containsKey('apiKeyRef'),
        isFalse,
      );
      expect(
        logs.where((line) => line.contains('settings save failed')),
        isNotEmpty,
        reason: '写盘失败必须经过 ASR 日志（forTesting 用 logSink 替代文件）',
      );
      expect(
        logs.any((line) => line.toLowerCase().contains('keychain')),
        isTrue,
        reason: '日志只允许出现后端名，不允许出现 Key 值',
      );
      expect(
        logs.any((line) => line.contains(secret)),
        isFalse,
        reason: '失败日志绝不能包含 Key 明文',
      );

      await blocker.delete(recursive: true);
      final retried = await service.applySettings(candidate, apiKey: secret);
      expect(retried.ok, isTrue);
      expect(retried.settings.apiKeyRef, AsrSettings.apiKeyRefKeychain);
      expect(store.secret, secret);
      expect(logs.any((line) => line.contains(secret)), isFalse);

      await AsrSettingsStore.debugDrainPendingWrites();
      final text = await _settingsFile.readAsString();
      expect(text, isNot(contains(secret)));
      expect(jsonDecode(text)['apiKeyRef'], 'keychain');
    });
  });

  group('apiKeyRef 决定读取后端（服务级，真实 ref → store）', () {
    late _KeychainHarness keychain;
    setUp(() => keychain = _KeychainHarness());
    tearDown(() => keychain.dispose());

    test('ref=file0600：Keychain 可用且存有旧 Key，也只读 0600 文件', () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefFile,
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(settings);
      await _keyFile.parent.create(recursive: true);
      await _keyFile.writeAsString('sk-file-0600-1');

      keychain.install(
        (call) async => switch (call.method) {
          'probe' => <String, Object?>{'available': true, 'status': 0},
          'get' => 'sk-keychain-stale-1',
          _ => null,
        },
      );

      final client = _reachableClient();
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        keychainChannel: _keychainChannel,
        httpClient: client,
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final availability = await service.probe();
      expect(availability.available, isTrue);
      expect(service.secretBackend, AsrSecretBackend.file);
      expect(client.gets, isNotEmpty);
      expect(
        client.gets.every((get) => get.bearer == 'sk-file-0600-1'),
        isTrue,
        reason: 'Bearer 必须来自 ref 指向的 0600 文件，而不是 Keychain 旧 Key',
      );
      expect(
        keychain.calls,
        isEmpty,
        reason: 'ref=file0600 时连 Keychain 的 get/probe 都不应发生',
      );
      expect(service.healthDetail.value, isNot(contains('sk-file-0600-1')));
    });

    test('ref=memory：不读 Keychain/0600 文件，缺 Key 时不可用且 0 HTTP', () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefMemory,
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(settings);
      await _keyFile.parent.create(recursive: true);
      await _keyFile.writeAsString('sk-disk-leftover-2');

      keychain.install(
        (call) async => switch (call.method) {
          'probe' => <String, Object?>{'available': true},
          'get' => 'sk-keychain-leftover-2',
          _ => null,
        },
      );

      var fileAccesses = 0;
      final fileStore = FileAsrSecretStore(
        fileResolver: () async {
          fileAccesses++;
          return _keyFile;
        },
      );
      final client = _reachableClient();
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        keychainChannel: _keychainChannel,
        fileStore: fileStore,
        httpClient: client,
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final first = await service.probe();
      expect(first.available, isFalse);
      expect(first.reason, contains('本次运行内存'));
      expect(first.reason, contains('重启'));
      expect(service.secretBackend, AsrSecretBackend.memory);
      expect(client.gets, isEmpty, reason: '没有 Key 就不得发任何 HTTP 请求');
      expect(keychain.calls, isEmpty, reason: 'ref=memory 不得读 Keychain');
      expect(fileAccesses, 0, reason: 'ref=memory 不得读 0600 文件');
      expect(await _keyFile.readAsString(), 'sk-disk-leftover-2');

      final second = await service.probe();
      expect(second.available, isFalse, reason: '第二次探测不得 fail-open');
      expect(second.reason, contains('本次运行内存'));
      expect(client.gets, isEmpty);
      expect(keychain.calls, isEmpty);
      expect(fileAccesses, 0);
    });

    test('ref=keychain 且 Keychain 不可用：明确报 -34018，不静默读 0600 文件',
        () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(settings);
      await _keyFile.parent.create(recursive: true);
      await _keyFile.writeAsString('sk-disk-stale-3');

      keychain.install((call) async {
        if (call.method == 'get') {
          throw PlatformException(
            code: 'keychain_get_failed',
            details: -34018,
          );
        }
        if (call.method == 'probe') {
          throw PlatformException(
            code: 'keychain_probe_failed',
            message: 'errSecMissingEntitlement',
            details: -34018,
          );
        }
        return null;
      });

      var fileAccesses = 0;
      final fileStore = FileAsrSecretStore(
        fileResolver: () async {
          fileAccesses++;
          return _keyFile;
        },
      );
      final client = _reachableClient();
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        keychainChannel: _keychainChannel,
        fileStore: fileStore,
        httpClient: client,
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final first = await service.probe();
      expect(first.available, isFalse);
      expect(first.reason, contains('macOS Keychain'));
      expect(first.reason, contains('-34018'));
      expect(service.health.value, AsrServiceHealth.unavailable);
      expect(
        client.gets,
        isEmpty,
        reason: 'Keychain 不可用时不得用磁盘旧 Key 发请求',
      );
      expect(fileAccesses, 0, reason: '不得静默回退去读 0600 文件');
      expect(await _keyFile.readAsString(), 'sk-disk-stale-3');
      expect(
        keychain.calls.map((call) => call.method),
        containsAll(<String>['get', 'probe']),
      );

      final second = await service.probe();
      expect(second.available, isFalse, reason: '第二次探测不得 fail-open');
      expect(second.reason, contains('-34018'));
      expect(client.gets, isEmpty);
      expect(fileAccesses, 0);
    });
  });

  group('clearKey 只清 apiKeyRef 指向的后端', () {
    late _KeychainHarness keychain;
    setUp(() => keychain = _KeychainHarness());
    tearDown(() => keychain.dispose());

    test('ref=file0600：只删 0600 文件，Keychain 旧 Key 原样保留', () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefFile,
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(settings);
      await _keyFile.parent.create(recursive: true);
      await _keyFile.writeAsString('sk-file-to-clear');

      String? keychainStored = 'sk-keychain-must-survive';
      keychain.install((call) async {
        switch (call.method) {
          case 'probe':
            return <String, Object?>{'available': true};
          case 'get':
            return keychainStored;
          case 'delete':
            keychainStored = null;
            return null;
        }
        return null;
      });

      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        keychainChannel: _keychainChannel,
        httpClient: _reachableClient(),
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final result = await service.applySettings(
        const AsrSettings(
          enabled: true,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
        clearKey: true,
      );
      expect(result.ok, isTrue);
      expect(result.settings.apiKeyRef, isNull);
      expect(result.message, contains('已清除 API Key'));
      expect(result.message, contains('0600'));
      expect(await _keyFile.exists(), isFalse, reason: 'ref 指向的 0600 文件被清除');
      expect(
        keychainStored,
        'sk-keychain-must-survive',
        reason: 'clearKey 不得删除 ref 之外的 Keychain',
      );
      expect(
        keychain.calls.where((call) => call.method == 'delete'),
        isEmpty,
        reason: '不得对 Keychain 发 delete',
      );

      await AsrSettingsStore.debugDrainPendingWrites();
      final text = await _settingsFile.readAsString();
      expect(jsonDecode(text).containsKey('apiKeyRef'), isFalse);
      expect(text, isNot(contains('sk-file-to-clear')));
    });

    test('ref=keychain：只删 Keychain，0600 文件旧 Key 原样保留', () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(settings);
      await _keyFile.parent.create(recursive: true);
      await _keyFile.writeAsString('sk-file-must-survive');

      String? keychainStored = 'sk-keychain-to-clear';
      keychain.install((call) async {
        switch (call.method) {
          case 'probe':
            return <String, Object?>{'available': true};
          case 'get':
            return keychainStored;
          case 'delete':
            keychainStored = null;
            return null;
        }
        return null;
      });

      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        keychainChannel: _keychainChannel,
        httpClient: _reachableClient(),
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final result = await service.applySettings(
        const AsrSettings(
          enabled: true,
          baseUrl: 'http://127.0.0.1:8390',
          mode: AsrMode.batch,
        ),
        clearKey: true,
      );
      expect(result.ok, isTrue);
      expect(result.settings.apiKeyRef, isNull);
      expect(result.message, contains('Keychain'));
      expect(keychainStored, isNull, reason: 'ref 指向的 Keychain 项被删除');
      expect(
        keychain.calls.where((call) => call.method == 'delete').length,
        1,
      );
      expect(
        await _keyFile.readAsString(),
        'sk-file-must-survive',
        reason: 'clearKey 不得删除 ref 之外的 0600 文件',
      );

      await AsrSettingsStore.debugDrainPendingWrites();
      expect(
        jsonDecode(await _settingsFile.readAsString()).containsKey('apiKeyRef'),
        isFalse,
      );
    });
  });

  group('Key 不落 JSON/日志', () {
    late _KeychainHarness keychain;
    setUp(() => keychain = _KeychainHarness());
    tearDown(() => keychain.dispose());

    test('ref=file0600 保存 Key：JSON/日志/文案无 Key，明文只在 0600 文件', () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefFile,
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(settings);
      keychain.install(
        (call) async => fail('ref=file0600 写 Key 不得访问 Keychain：${call.method}'),
      );

      final logs = <String>[];
      final client = _reachableClient();
      final service = AsrService.forTesting(
        settingsLoader: AsrSettingsStore.loadSettings,
        settingsSaver: AsrSettingsStore.saveSettings,
        keychainChannel: _keychainChannel,
        httpClient: client,
        logSink: logs.add,
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      const secret = 'sk-json-log-clean-8';
      final applied = await service.applySettings(settings, apiKey: secret);
      expect(applied.ok, isTrue);
      expect(applied.settings.apiKeyRef, AsrSettings.apiKeyRefFile);
      expect(applied.message, contains('0600'));
      expect(applied.message, isNot(contains(secret)));
      expect(
        keychain.calls,
        isEmpty,
        reason: 'ref=file0600 写 Key 不得访问 Keychain',
      );

      await AsrSettingsStore.debugDrainPendingWrites();
      final text = await _settingsFile.readAsString();
      expect(text, isNot(contains(secret)));
      expect((jsonDecode(text) as Map).containsKey('apiKey'), isFalse);
      expect(jsonDecode(text)['apiKeyRef'], 'file0600');

      expect(await _keyFile.readAsString(), secret);
      expect((await _keyFile.stat()).mode & 0x1FF, 0x180);

      final availability = await service.probe();
      expect(availability.available, isTrue);
      expect(client.gets.every((get) => get.bearer == secret), isTrue);
      expect(service.healthDetail.value, isNot(contains(secret)));
      expect(
        logs.any((line) => line.contains(secret)),
        isFalse,
        reason: 'soundcore-asr.log 绝不能出现 Key 明文',
      );

      final offenders = <String>[];
      await for (final entity in _root.root.list(recursive: true)) {
        if (entity is! File || entity.path == _keyFile.path) continue;
        final bytes = await entity.readAsBytes();
        if (latin1.decode(bytes, allowInvalid: true).contains(secret)) {
          offenders.add(entity.path);
        }
      }
      expect(
        offenders,
        isEmpty,
        reason: '除 0600 容器文件外不得出现明文 Key（$offenders）',
      );
    });

    test('生产 AsrService.instance：真实 soundcore-asr.log 不含 Key 明文', () async {
      const settings = AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:8390',
        apiKeyRef: AsrSettings.apiKeyRefFile,
        mode: AsrMode.batch,
      );
      await _writeSettingsFile(settings);
      keychain.install(
        (call) async => fail('ref=file0600 写 Key 不得访问 Keychain：${call.method}'),
      );

      // 生产单例保留 logSink=null，_log 才会真正写 AppPaths.logsPath；
      // forTesting 会把日志固定改道到注入的 sink。
      final service = AsrService.instance;
      addTearDown(service.stop);
      await service.loadSettings();

      const secret = 'sk-prod-log-file-9';
      final applied = await service.applySettings(settings, apiKey: secret);
      expect(applied.ok, isTrue);

      final blocker = Directory('${_settingsFile.path}.tmp');
      await blocker.create(recursive: true);
      addTearDown(() async {
        if (await blocker.exists()) await blocker.delete(recursive: true);
      });
      final failed = await service.applySettings(settings, apiKey: secret);
      expect(failed.ok, isFalse);
      await blocker.delete(recursive: true);

      final logFile = service.logFile;
      expect(await logFile.exists(), isTrue, reason: 'Release 下日志必须落文件');
      final logText = await logFile.readAsString();
      expect(logText, contains('settings save failed'));
      expect(
        logText.toLowerCase(),
        contains('file0600'),
        reason: '日志只允许出现后端名（file0600），不允许出现 Key 值',
      );
      expect(logText, isNot(contains(secret)));
      expect(logText, isNot(contains('Bearer')));
    });
  });
}
