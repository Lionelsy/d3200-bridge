// ASR 保存事务日志（AsrSecretSaveJournal）的恢复测试。
//
// 被测契约（W17d4 D 组）：
//  * `applySettings` 先写 settings、再写 Key；Key 写入无法确认（返回 false /
//    平台调用超时）时保留 `<support>/AnkerRecorder/asr_secret_save.json`，
//    进程内置 pending，不提交内存配置，也不回滚或删除任何 Key；
//  * `loadSettings` 每次重读 journal，重启后 pending 仍然生效；
//  * pending 时 `probe`/`start`（以及 `startTake`/`_beginTake`）在发出任何
//    HTTP/WS/PcmTap 动作之前 fail-closed；
//  * 只有一次“带 Key 操作”的保存确认 Key 成功且 journal clear 成功，才解除；
//  * journal 内容恒为 `{version:1, op, targetRef}`（不含 Key）；`targetRef`
//    记录失败清除原本针对的后端，重启后 retry clear 仍能删除正确的旧 Key；
//  * 旧格式/损坏记录按 `targetRef=null` 的 pending 处理：clear 拒绝猜测后端，
//    不删除任何 Key，journal 原样保留；
//  * 仅改 URL 的保存也会推进 credentials epoch：保存期间启动的在途 probe
//    不得在保存提交后发布 old.example 的 transport/ready 缓存。
//
// 覆盖：
//   ① Key 写入返回 false 但 Keychain 已落盘 → journal/pending，新实例
//      probe/start 0 请求，文案可执行；
//   ② 重启：旧 settings old.example + 旧 Key，新 Key 已落盘但保存失败 →
//      旧 URL 不会收到新 Key；
//   ③ pending 时无 Key 的保存被拒绝，journal 保留、settings 不写；
//   ④ 在途 prepare 的 `store.read()` 阻塞期间保存失败并置 pending →
//      放行后不得把新 Key 发往 old.example；
//   ⑤ clear 失败：settings 已 ref=null、journal 记录原 ref、旧 Key 仍在；
//      新实例 loadSettings 后 retry clear 必须真正删除旧 Key 并清 journal；
//   ⑥ 跨 ref 保存失败不删除新后端既有的 Key；
//   ⑦ 失败后重试成功：journal 清除，新 Key + 新 URL 在 wire 上生效；
//   ⑧ journal 文件只含版本/操作/目标后端，不含 Key；
//   ⑨ journal targetRef 为空/损坏 → clear fail-closed，无删除、journal 不动；
//   ⑩ URL-only 保存与在途 probe 竞态 → 不发布 old.example 的 ready，
//      start 必须重新探测新 URL（不得 ready 而 0 请求）；
//   ⑪ pending 时 startTake 不得走 auto 降级分支复活 batch；
//   ⑫ pending 时已排队 take 在 ready 回调里被 _beginTake 丢弃（先对照无
//      pending 时同一路径确实会开会话）；
//   ⑬ journal 父目录 chmod 000 → clear 返回 false 且 marker 仍在。
//
// 全部使用真实 `AsrSettingsStore` + 隔离的 AppPaths 临时根；HTTP 侧用
// `RecordingHttpClient` 证明请求 URI/“0 请求”，用 loopback `FakeAsrServer`
// 证明真实 wire（Authorization、/health、/v1/models、WS）；Keychain 用
// MethodChannel mock，0600 文件后端用真实 `FileAsrSecretStore`。等待一律是
// 条件 + 截止时间（`waitUntil`）；只有“证明某件事不会发生”的负向断言使用
// 有界的观察窗口。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/asr_settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';

const MethodChannel _keychainChannel = MethodChannel(
  KeychainAsrSecretStore.channelName,
);

const String _oldUrl = 'http://old.example';
const String _newUrl = 'http://new.example';
const String _oldKey = 'sk-old-pending-save';
const String _newKey = 'sk-new-pending-save';
const String _firstKey = 'sk-first-pending-save';
const String _retryKey = 'sk-retry-pending-save';
const String _existingKeychainKey = 'sk-existing-keychain';

const AsrSettings _oldFileSettings = AsrSettings(
  enabled: true,
  baseUrl: _oldUrl,
  apiKeyRef: AsrSettings.apiKeyRefFile,
  mode: AsrMode.batch,
);

const AsrSettings _oldKeychainSettings = AsrSettings(
  enabled: true,
  baseUrl: _oldUrl,
  apiKeyRef: AsrSettings.apiKeyRefKeychain,
  mode: AsrMode.batch,
);

AsrSettings _candidate(
  String baseUrl, {
  String? apiKeyRef = AsrSettings.apiKeyRefFile,
}) {
  return AsrSettings(
    enabled: true,
    baseUrl: baseUrl,
    apiKeyRef: apiKeyRef,
    mode: AsrMode.batch,
  );
}

late AppTestRoot _root;
late File _settingsFile;
late File _keyFile;
late File _journalFile;

/// Writes settings through the production serializer so byte comparisons after
/// a no-op save are meaningful.
Future<void> _seedSettings(AsrSettings settings) async {
  await AsrSettingsStore.saveSettings(settings);
  await AsrSettingsStore.debugDrainPendingWrites();
}

Future<Map<String, dynamic>> _settingsJson() async =>
    jsonDecode(await _settingsFile.readAsString()) as Map<String, dynamic>;

Future<bool> _journalExists() => const AsrSecretSaveJournal().exists();

/// A reachable probe answer; the recording client keeps every URI/bearer so a
/// test can prove which host received which credential.
RecordingHttpClient _reachableClient() => RecordingHttpClient(
  onGet: (uri, bearer) async =>
      AsrHttpResult(statusCode: 200, body: utf8.encode('{}')),
);

/// Builds a service over the isolated root and registers disposal.
AsrService _buildService({
  AsrSecretStore? secretStore,
  FileAsrSecretStore? fileStore,
  MethodChannel? keychainChannel,
  AsrHttpClient? httpClient,
  AsrSettingsLoader? settingsLoader,
  AsrSettingsSaver? settingsSaver,
  List<String>? logs,
  int? pcmPort,
}) {
  final service = AsrService.forTesting(
    settingsLoader: settingsLoader ?? AsrSettingsStore.loadSettings,
    settingsSaver: settingsSaver ?? AsrSettingsStore.saveSettings,
    secretStore: secretStore,
    fileStore: fileStore,
    keychainChannel: keychainChannel,
    httpClient: httpClient ?? _reachableClient(),
    pcmPort: pcmPort ?? 17890,
    logSink: logs?.add,
  );
  addTearDown(service.dispose);
  return service;
}

/// Raw journal bytes for the fail-closed (empty/corrupt `targetRef`) cases.
Future<void> _writeJournalRaw(String raw) async {
  await _journalFile.parent.create(recursive: true);
  await _journalFile.writeAsString(raw);
}

/// Root and Windows cannot reproduce directory permission denials.
bool _skipUnlessDirectoryPermissionsEnforced() {
  if (Platform.isWindows) {
    markTestSkipped('needs Unix directory permissions');
    return true;
  }
  final uid = Process.runSync('id', ['-u']).stdout.toString().trim();
  if (uid == '0') {
    markTestSkipped('root bypasses directory permissions');
    return true;
  }
  return false;
}

/// Everything under the test root except explicitly allowed secret files must
/// not contain any of [secrets] (latin-1 so arbitrary bytes never throw).
Future<void> _expectNoSecretsOnDisk(
  List<String> secrets, {
  Set<String> allowedFiles = const <String>{},
}) async {
  final offenders = <String>[];
  await for (final entity in _root.root.list(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is! File) continue;
    if (allowedFiles.contains(entity.path)) continue;
    final text = latin1.decode(await entity.readAsBytes(), allowInvalid: true);
    for (final secret in secrets) {
      if (text.contains(secret)) {
        offenders.add('${entity.path} 含 $secret');
      }
    }
  }
  expect(offenders, isEmpty, reason: '除显式允许的文件外不得出现明文 Key（$offenders）');
}

/// Test double for the macOS Keychain MethodChannel.
class _KeychainHarness {
  final List<MethodCall> calls = <MethodCall>[];
  String? secret;

  /// `set` persists the value and *then* throws, like a SecItemUpdate that
  /// completed before the platform call timed out.
  bool setPersistsThenThrows = false;

  /// `set` throws without touching the existing item.
  bool failSet = false;

  bool failDelete = false;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_keychainChannel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'probe':
              return <String, Object?>{'available': true, 'status': 0};
            case 'get':
              return secret;
            case 'set':
              final value = (call.arguments as Map)['value'] as String;
              if (failSet) {
                throw PlatformException(
                  code: 'errSecInteractionNotAllowed',
                  message: 'set rejected by test',
                );
              }
              secret = value;
              if (setPersistsThenThrows) {
                throw PlatformException(
                  code: 'errSecInteractionNotAllowed',
                  message: 'set timed out after persisting',
                );
              }
              return true;
            case 'delete':
              if (failDelete) {
                throw PlatformException(
                  code: 'errSecInteractionNotAllowed',
                  message: 'delete rejected by test',
                );
              }
              secret = null;
              return null;
          }
          return null;
        });
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_keychainChannel, null);
  }

  int callsTo(String method) =>
      calls.where((call) => call.method == method).length;
}

/// Fake store that records the new Key and then reports failure, exactly the
/// “platform call timed out after the value landed” state.
class _PersistedButUnconfirmedStore extends RecordingSecretStore {
  _PersistedButUnconfirmedStore({required super.backendValue, super.initial});

  @override
  Future<bool> write(String secret) async {
    await super.write(secret);
    return false;
  }
}

/// Real 0600 file backend whose `write` persists the value and then returns
/// false, so a “restart” can read the new Key from the same file.
class _UnconfirmedFileWriteStore extends FileAsrSecretStore {
  @override
  Future<bool> write(String secret) async {
    await super.write(secret);
    return false;
  }
}

/// `read()` blocks until [releaseRead]; `write()` persists and reports false.
class _BlockingUnconfirmedStore extends RecordingSecretStore {
  _BlockingUnconfirmedStore({required super.backendValue, super.initial});

  final Completer<void> readStarted = Completer<void>();
  final Completer<void> _readGate = Completer<void>();

  @override
  Future<String?> read() async {
    if (!readStarted.isCompleted) readStarted.complete();
    await _readGate.future;
    return super.read();
  }

  @override
  Future<bool> write(String secret) async {
    await super.write(secret);
    return false;
  }

  void releaseRead() {
    if (!_readGate.isCompleted) _readGate.complete();
  }
}

/// Real 0600 file backend whose clear reports failure without touching the key
/// file until the test flips [failDelete].
class _ClearFailFileStore extends FileAsrSecretStore
    implements AsrSecretStoreDeletion {
  bool failDelete = true;

  @override
  Future<bool> deleteWithResult() async {
    if (failDelete) return false;
    return super.deleteWithResult();
  }
}

/// First write persists and reports false; after [unconfirmed] is cleared the
/// same backend reports success.
class _FlakyWriteStore extends RecordingSecretStore {
  _FlakyWriteStore({required super.backendValue, super.initial});

  bool unconfirmed = false;

  @override
  Future<bool> write(String secret) async {
    final stored = await super.write(secret);
    if (unconfirmed && stored) return false;
    return stored;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // fake_async's binding replaces HttpClient with a mock that answers 400.
  // The loopback FakeAsrServer case below needs the real implementation.
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_pending_save_');
    _settingsFile = await AppPaths.documentsFile('asr_settings.json');
    _keyFile = await AppPaths.supportFile(FileAsrSecretStore.keyFileName);
    _journalFile = await AppPaths.supportFile(AsrSecretSaveJournal.fileName);
  });

  tearDownAll(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    AsrSettingsStore.debugFileOverride = null;
    await AsrSettingsStore.debugDrainPendingWrites();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    AsrSettingsStore.debugFileOverride = null;
    await AsrSettingsStore.debugDrainPendingWrites();
    await _resetRoot();
  });

  tearDown(() async {
    await AsrSettingsStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
  });

  test('① Key 写入返回 false 但已落盘：journal/pending，新实例 probe/start 0 请求', () async {
    await _seedSettings(_oldKeychainSettings);
    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..setPersistsThenThrows = true
      ..install();
    addTearDown(keychain.dispose);

    final client = _reachableClient();
    final logs = <String>[];
    final service = _buildService(
      keychainChannel: _keychainChannel,
      httpClient: client,
      logs: logs,
    );
    await service.loadSettings();
    expect(service.settings, _oldKeychainSettings);

    final failed = await service.applySettings(
      const AsrSettings(
        enabled: true,
        baseUrl: _newUrl,
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
        mode: AsrMode.batch,
      ),
      apiKey: _newKey,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, contains('待确认'));
    expect(failed.message, contains('请重试'), reason: '失败文案必须可执行');
    expect(failed.message, isNot(contains(_newKey)));
    expect(keychain.callsTo('set'), 1);
    expect(keychain.secret, _newKey, reason: '平台调用超时，但新的 Key 已经落盘');
    expect(keychain.callsTo('delete'), 0, reason: '状态不确定时不得删除新后端');
    expect(await _journalExists(), isTrue, reason: 'journal 必须保留');
    expect(await _journalFile.exists(), isTrue);
    expect(service.settings, _oldKeychainSettings, reason: '失败不得提交内存配置');
    expect(
      (await _settingsJson())['baseUrl'],
      _newUrl,
      reason: 'settings 在 Key 之前写入，磁盘上已经是新 URL',
    );

    // 重启：全新的 AsrService，共享同一 Keychain 与 journal 文件。
    final restartedClient = _reachableClient();
    final restarted = _buildService(
      keychainChannel: _keychainChannel,
      httpClient: restartedClient,
    );
    await restarted.loadSettings();
    expect(restarted.settings.baseUrl, _newUrl);
    expect(keychain.callsTo('get'), 0, reason: 'pending 时不得读取后端凭证');

    final availability = await restarted.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, contains('待确认'));
    expect(availability.reason, contains('请重新保存设置'));
    expect(restarted.health.value, AsrServiceHealth.unavailable);
    expect(restarted.healthDetail.value, contains('请重新保存设置'));
    expect(restartedClient.gets, isEmpty, reason: 'pending 探测不得发任何请求');

    restarted.start();
    await waitUntil(
      () =>
          restarted.health.value == AsrServiceHealth.unavailable &&
          (restarted.healthDetail.value ?? '').contains('请重新保存设置'),
      reason: 'pending start 必须落到 unavailable/状态待确认',
    );
    expect(restartedClient.gets, isEmpty, reason: 'pending start 不得发任何请求');
    expect(keychain.callsTo('get'), 0);
    expect(logs.any((line) => line.contains(_newKey)), isFalse);
    expect(logs.any((line) => line.contains(_oldKey)), isFalse);
  });

  test(
    '② 重启：旧 settings old.example + 旧 Key，新 Key 写失败后旧 URL 收不到新 Key',
    () async {
      await _seedSettings(_oldFileSettings);
      final oldBytes = await _settingsFile.readAsBytes();
      expect(await FileAsrSecretStore().write(_oldKey), isTrue);

      final firstClient = _reachableClient();
      final first = _buildService(
        fileStore: _UnconfirmedFileWriteStore(),
        httpClient: firstClient,
      );
      await first.loadSettings();
      expect(first.settings, _oldFileSettings);

      // 先在旧配置上建立已准备好的 transport，后面证明 pending 检查必须
      // 排在任何缓存复用之前。
      final ready = await first.probe();
      expect(ready.available, isTrue);
      final requestsBeforeFailure = firstClient.gets.length;
      expect(requestsBeforeFailure, greaterThan(0));

      // Key-only 保存：URL 仍是 old.example；新 Key 已写入 0600 文件，但
      // 平台调用返回 false（模拟写超时）。
      final failed = await first.applySettings(
        _oldFileSettings,
        apiKey: _newKey,
      );
      expect(failed.ok, isFalse);
      expect(failed.message, contains('请重试'));
      expect(await _keyFile.readAsString(), _newKey, reason: '模拟写入超时但值已落盘');
      expect(await _journalExists(), isTrue);
      expect(
        await _settingsFile.readAsBytes(),
        oldBytes,
        reason: 'settings 内容不变',
      );
      expect((await _settingsJson())['baseUrl'], _oldUrl);
      expect(first.settings, _oldFileSettings);

      // 同一进程内 transport 已经 prepared=true；pending 仍必须先拦截。
      final sameProcess = await first.probe();
      expect(sameProcess.available, isFalse);
      expect(sameProcess.reason, contains('请重新保存设置'));
      expect(
        firstClient.gets.length,
        requestsBeforeFailure,
        reason: 'pending 检查必须先于已准备 transport 的缓存命中',
      );

      // 重启：新 AsrService 读同一份 settings + journal + 0600 Key。
      final restartedClient = _reachableClient();
      final restarted = _buildService(httpClient: restartedClient);
      await restarted.loadSettings();
      expect(restarted.settings.baseUrl, _oldUrl);
      expect(restarted.settings.apiKeyRef, AsrSettings.apiKeyRefFile);

      final availability = await restarted.probe();
      expect(availability.available, isFalse);
      expect(availability.reason, contains('请重新保存设置'));
      expect(
        restartedClient.gets,
        isEmpty,
        reason: '旧 URL 不得收到任何请求，更不得收到新的 Bearer Key',
      );

      restarted.start();
      await waitUntil(
        () =>
            restarted.health.value == AsrServiceHealth.unavailable &&
            (restarted.healthDetail.value ?? '').contains('请重新保存设置'),
        reason: '重启后的 start 必须被 journal 拦截',
      );
      expect(restartedClient.gets, isEmpty);
      expect(
        await _keyFile.readAsString(),
        _newKey,
        reason: '后端里仍是新 Key，证明只有 journal 在拦截旧 URL',
      );
    },
  );

  test('③ pending 时无 Key 的保存不能清 pending：失败、journal 保留、settings 不写', () async {
    await _seedSettings(_oldFileSettings);
    final oldBytes = await _settingsFile.readAsBytes();
    await _journalFile.parent.create(recursive: true);
    await _journalFile.writeAsString('{"version":1}');

    final saves = <AsrSettings>[];
    final store = RecordingSecretStore(
      backendValue: AsrSecretBackend.file,
      initial: _oldKey,
    );
    final client = _reachableClient();
    final service = _buildService(
      secretStore: store,
      httpClient: client,
      settingsSaver: (settings) async {
        saves.add(settings);
        await AsrSettingsStore.saveSettings(settings);
      },
    );
    await service.loadSettings();
    expect(service.settings, _oldFileSettings);

    final failed = await service.applySettings(
      _oldFileSettings.copyWith(model: 'must-not-save'),
    );
    expect(failed.ok, isFalse);
    expect(failed.message, contains('上次 ASR 保存未完成'));
    expect(failed.message, contains('请重新填写 API Key 或清除后重试'));
    expect(saves, isEmpty, reason: 'pending 拒绝必须发生在写 settings 之前');
    expect(await _settingsFile.readAsBytes(), oldBytes);
    expect(await _journalExists(), isTrue, reason: '无 Key 的保存不得清除 journal');
    expect(store.writeCalls, 0);
    expect(store.deleteCalls, 0);
    expect(service.settings, _oldFileSettings);

    final availability = await service.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, contains('请重新保存设置'));
    expect(client.gets, isEmpty);
  });

  test('④ 在途 prepare 遇并发保存：放行后不得把新 Key 发往 old.example', () async {
    await _seedSettings(_oldFileSettings);
    final store = _BlockingUnconfirmedStore(
      backendValue: AsrSecretBackend.file,
      initial: _oldKey,
    );
    final client = _reachableClient();
    final logs = <String>[];
    final service = _buildService(
      secretStore: store,
      httpClient: client,
      logs: logs,
    );
    await service.loadSettings();

    // 让 prepare 卡在 _ensureKey 的 store.read()：此时 endpoint 已经取到
    // old.example。
    final probeFuture = service.probe();
    await store.readStarted.future.timeout(const Duration(seconds: 5));

    final failed = await service.applySettings(
      const AsrSettings(
        enabled: true,
        baseUrl: _newUrl,
        apiKeyRef: AsrSettings.apiKeyRefFile,
        mode: AsrMode.batch,
      ),
      apiKey: _newKey,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, contains('待确认'));
    expect(store.secret, _newKey, reason: '新 Key 已写入假后端；若放行后继续，prepare 会读到它');
    expect(await _journalExists(), isTrue);

    store.releaseRead();
    final availability = await probeFuture;
    expect(availability.available, isFalse);
    expect(availability.reason, contains('请重新保存设置'));
    expect(service.healthDetail.value, contains('请重新保存设置'));
    expect(
      client.gets,
      isEmpty,
      reason: '旧 URL 绝不能收到这次 prepare 的请求（尤其不能带 Bearer $_newKey）',
    );
    expect(store.readCalls, 1);
    expect(logs.any((line) => line.contains(_newKey)), isFalse);
  });

  test('⑤ clear 失败：settings ref=null、journal 记录原 ref；重启后 retry 才算清除', () async {
    await _seedSettings(_oldFileSettings);
    final store = _ClearFailFileStore();
    expect(await store.write(_oldKey), isTrue);
    final client = _reachableClient();
    final service = _buildService(fileStore: store, httpClient: client);
    await service.loadSettings();
    expect(service.settings.apiKeyRef, AsrSettings.apiKeyRefFile);

    final failed = await service.applySettings(
      const AsrSettings(enabled: true, baseUrl: _oldUrl, mode: AsrMode.batch),
      clearKey: true,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, contains('待确认'));
    expect(failed.message, contains('请重试'));
    expect(await _keyFile.readAsString(), _oldKey, reason: '删除未确认时旧 Key 必须仍在');
    final json = await _settingsJson();
    expect(
      json.containsKey('apiKeyRef'),
      isFalse,
      reason: 'settings 文件已在 Key 清除之前写成 ref=null',
    );
    expect(await _journalExists(), isTrue);
    expect(
      await _journalFile.readAsString(),
      '{"version":1,"op":"clear","targetRef":"file0600"}',
      reason: 'journal 必须记录失败清除原本针对的后端，重启后才有据可依',
    );
    expect(
      service.settings.apiKeyRef,
      AsrSettings.apiKeyRefFile,
      reason: 'Key 清除失败不得提交内存配置',
    );

    // 新实例/进程：settings 已是 ref=null，唯一能说明旧后端的是 journal。
    final restartedClient = _reachableClient();
    final restarted = _buildService(
      fileStore: store,
      httpClient: restartedClient,
    );
    await restarted.loadSettings();
    expect(restarted.settings.apiKeyRef, isNull);
    final blocked = await restarted.probe();
    expect(blocked.available, isFalse);
    expect(blocked.reason, contains('请重新保存设置'));
    expect(restartedClient.gets, isEmpty, reason: 'journal 必须阻止 probe');

    // 后端恢复可用后，retry clear 必须真的删掉旧 Key，而不是“已保存但 Key 还在”。
    store.failDelete = false;
    final retried = await restarted.applySettings(
      const AsrSettings(enabled: true, baseUrl: _oldUrl, mode: AsrMode.batch),
      clearKey: true,
    );
    expect(retried.ok, isTrue, reason: 'ok=true 只能在 Key 确实删除后出现');
    expect(retried.message, contains('已清除 API Key'));
    expect(retried.settings.apiKeyRef, isNull);
    expect(await _keyFile.exists(), isFalse, reason: '旧 Key 文件必须被删除');
    expect(await _journalExists(), isFalse, reason: '确认清除后 journal 必须消失');
    expect(await _journalFile.exists(), isFalse);

    final after = await restarted.probe();
    expect(after.available, isTrue);
    expect(restartedClient.gets, isNotEmpty);
    expect(
      restartedClient.gets.every((get) => get.uri.host == 'old.example'),
      isTrue,
    );
    expect(
      restartedClient.gets.every((get) => get.bearer == null),
      isTrue,
      reason: 'ref 清除后必须匿名探测，不得再发送旧 Key',
    );
    expect(restartedClient.gets.any((get) => get.bearer == _oldKey), isFalse);
  });

  test('⑥ 跨 ref 保存失败不删除新后端既有的 Key', () async {
    await _seedSettings(_oldFileSettings);
    final fileStore = FileAsrSecretStore();
    expect(await fileStore.write(_oldKey), isTrue);
    final keychain = _KeychainHarness()
      ..secret = _existingKeychainKey
      ..failSet = true
      ..install();
    addTearDown(keychain.dispose);

    final client = _reachableClient();
    final service = _buildService(
      fileStore: fileStore,
      keychainChannel: _keychainChannel,
      httpClient: client,
    );
    await service.loadSettings();
    expect(service.settings.apiKeyRef, AsrSettings.apiKeyRefFile);

    final failed = await service.applySettings(
      const AsrSettings(
        enabled: true,
        baseUrl: _newUrl,
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
        mode: AsrMode.batch,
      ),
      apiKey: _newKey,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, contains('请重试'));
    expect(keychain.callsTo('set'), 1);
    expect(keychain.callsTo('delete'), 0, reason: '保存失败不得删除新 ref 后端既有的 Key');
    expect(keychain.secret, _existingKeychainKey, reason: '新后端原有的 Key 必须原样保留');
    expect(await _keyFile.readAsString(), _oldKey, reason: '旧 ref 也不得被触碰');
    expect(await _journalExists(), isTrue);
    expect(
      (await _settingsJson())['apiKeyRef'],
      AsrSettings.apiKeyRefKeychain,
      reason: 'settings 先于 Key 写入；pending 阻止它被使用',
    );
    expect(service.settings.apiKeyRef, AsrSettings.apiKeyRefFile);

    final blocked = await service.probe();
    expect(blocked.available, isFalse);
    expect(blocked.reason, contains('请重新保存设置'));
    expect(client.gets, isEmpty, reason: '跨 ref 失败后 probe 不得发请求');
    expect(keychain.callsTo('delete'), 0);
  });

  test('⑦ 失败后重试成功：journal 清除，新 Key + 新 URL 在 wire 上生效', () async {
    final oldServer = await FakeAsrServer.start();
    final newServer = await FakeAsrServer.start();
    addTearDown(oldServer.close);
    addTearDown(newServer.close);
    final base = AsrSettings(
      enabled: true,
      baseUrl: oldServer.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefFile,
      mode: AsrMode.batch,
    );
    await _seedSettings(base);

    final store = _FlakyWriteStore(
      backendValue: AsrSecretBackend.file,
      initial: _oldKey,
    )..unconfirmed = true;
    final http = AsrHttpClient();
    addTearDown(http.close);
    final logs = <String>[];
    final service = _buildService(
      secretStore: store,
      httpClient: http,
      logs: logs,
    );
    await service.loadSettings();

    final first = await service.applySettings(
      _candidate(newServer.baseUrl),
      apiKey: _firstKey,
    );
    expect(first.ok, isFalse);
    expect(first.message, contains('请重试'));
    expect(await _journalExists(), isTrue);
    expect(store.secret, _firstKey);
    expect(service.settings, base, reason: '失败不得提交内存配置');

    store.unconfirmed = false;
    final candidate = _candidate(newServer.baseUrl);
    final retried = await service.applySettings(candidate, apiKey: _retryKey);
    expect(retried.ok, isTrue, reason: '一次失败不得卡死后续保存');
    expect(retried.message, isNot(contains(_retryKey)));
    expect(retried.settings, candidate);
    expect(service.settings, candidate);
    expect(store.secret, _retryKey);
    expect(await _journalExists(), isFalse, reason: '成功保存后 journal 必须清除');
    expect(await _journalFile.exists(), isFalse);
    expect(
      await _settingsFile.readAsString(),
      isNot(contains(_retryKey)),
      reason: 'settings JSON 不得包含 Key',
    );
    expect(await _settingsJson(), containsPair('baseUrl', newServer.baseUrl));

    final availability = await service.probe();
    expect(availability.available, isTrue);
    expect(service.health.value, AsrServiceHealth.stopped);
    expect(service.healthDetail.value, isNot(contains('待确认')));
    expect(oldServer.requests, isEmpty, reason: '旧 URL 不应再收到请求');
    expect(newServer.requests, isNotEmpty, reason: '重试后必须真的探测新 URL');
    expect(newServer.getPaths, containsAll(<String>['/health', '/v1/models']));
    expect(newServer.sawStreamRequest, isFalse, reason: 'batch 模式不得开 WS');
    for (final headers in newServer.requestHeaders) {
      expect(headers['authorization'], <String>[
        'Bearer $_retryKey',
      ], reason: 'wire 上必须使用重试保存的新 Key');
    }
    expect(
      newServer.requestHeaders.any(
        (headers) => (headers['authorization'] ?? const <String>[]).any(
          (value) => value.contains(_firstKey) || value.contains(_oldKey),
        ),
      ),
      isFalse,
    );
    expect(logs.any((line) => line.contains(_retryKey)), isFalse);
    expect(logs.any((line) => line.contains(_firstKey)), isFalse);
  });

  test('⑧ journal 文件只含版本/操作/目标后端，不含 Key', () async {
    await _seedSettings(_oldFileSettings);
    final store = _PersistedButUnconfirmedStore(
      backendValue: AsrSecretBackend.file,
      initial: _oldKey,
    );
    final logs = <String>[];
    final service = _buildService(
      secretStore: store,
      httpClient: _reachableClient(),
      logs: logs,
    );
    await service.loadSettings();

    final failed = await service.applySettings(
      const AsrSettings(
        enabled: true,
        baseUrl: _newUrl,
        apiKeyRef: AsrSettings.apiKeyRefFile,
        mode: AsrMode.batch,
      ),
      apiKey: _newKey,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, isNot(contains(_newKey)));
    expect(store.secret, _newKey);
    expect(await _journalFile.exists(), isTrue);

    final bytes = await _journalFile.readAsBytes();
    expect(
      utf8.decode(bytes),
      '{"version":1,"op":"write","targetRef":"file0600"}',
    );
    expect(
      (jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>)['version'],
      1,
    );
    expect(latin1.decode(bytes, allowInvalid: true), isNot(contains(_newKey)));
    expect(latin1.decode(bytes, allowInvalid: true), isNot(contains(_oldKey)));
    expect(
      await File('${_journalFile.path}.tmp').exists(),
      isFalse,
      reason: '原子写完成后不得留下 tmp',
    );

    expect(await _settingsFile.readAsString(), isNot(contains(_newKey)));
    expect(
      (await _settingsJson()).containsKey('apiKey'),
      isFalse,
      reason: 'settings JSON 从未有 apiKey 字段',
    );
    expect(logs.any((line) => line.contains(_newKey)), isFalse);
    expect(service.healthDetail.value, isNot(contains(_newKey)));
    await _expectNoSecretsOnDisk(<String>[_oldKey, _newKey]);
  });

  test('⑨ journal targetRef 为空/损坏：clear 拒绝猜测后端，不删除任何 Key', () async {
    // settings 已因一次失败清除写成 ref=null；journal 是唯一线索。
    const anonymousOld = AsrSettings(
      enabled: true,
      baseUrl: _oldUrl,
      mode: AsrMode.batch,
    );
    await _seedSettings(anonymousOld);
    final settingsBytes = await _settingsFile.readAsBytes();
    final store = RecordingSecretStore(
      backendValue: AsrSecretBackend.file,
      initial: _oldKey,
    );
    final client = _reachableClient();
    final saves = <AsrSettings>[];
    final service = _buildService(
      secretStore: store,
      httpClient: client,
      settingsSaver: (settings) async {
        saves.add(settings);
        await AsrSettingsStore.saveSettings(settings);
      },
    );
    await service.loadSettings();
    expect(service.settings.apiKeyRef, isNull);

    const raws = <String>[
      '{"version":1}', // 旧格式：没有 op/targetRef
      '{"version":1,"op":"clear","targetRef":""}', // 空 ref
      '{"version":1,"op":"clear","targetRef":42}', // 类型损坏
      'not-json{', // 完全损坏
    ];
    for (final raw in raws) {
      await _writeJournalRaw(raw);
      await service.loadSettings();
      final failed = await service.applySettings(anonymousOld, clearKey: true);
      expect(failed.ok, isFalse, reason: '$raw 必须 fail-closed');
      expect(
        failed.message,
        '无法确认要清除的密钥后端，请重新填写 API Key',
        reason: '$raw 不得猜一个后端去删',
      );
      expect(
        await _journalFile.readAsString(),
        raw,
        reason: '$raw：拒绝时不得改写/清除 journal',
      );
      expect(saves, isEmpty, reason: '$raw：拒绝必须发生在写 settings 之前');
      expect(await _settingsFile.readAsBytes(), settingsBytes);
      expect(store.writeCalls, 0);
      expect(store.deleteCalls, 0, reason: '$raw：不得删除任何后端');
      expect(service.settings, anonymousOld);
    }

    final blocked = await service.probe();
    expect(blocked.available, isFalse);
    expect(blocked.reason, contains('请重新保存设置'));
    expect(client.gets, isEmpty, reason: 'pending 时探测不得发请求');
    expect(store.deleteCalls, 0);
  });

  test('⑩ URL-only 保存竞态：不发布 old.example 的 ready，新 URL 必须被真正探测', () async {
    final newServer = await FakeAsrServer.start();
    addTearDown(newServer.close);
    await _seedSettings(_oldFileSettings);
    expect(await FileAsrSecretStore().write(_oldKey), isTrue);

    final saveStarted = Completer<void>();
    final saveGate = Completer<void>();
    Future<void> blockingSaver(AsrSettings settings) async {
      if (!saveStarted.isCompleted) saveStarted.complete();
      await saveGate.future;
      await AsrSettingsStore.saveSettings(settings);
    }

    final oldHealthSeen = Completer<void>();
    final oldHealthGate = Completer<void>();
    final realHttp = AsrHttpClient();
    addTearDown(realHttp.close);
    final client = RecordingHttpClient(
      onGet: (uri, bearer) async {
        if (uri.host == 'old.example') {
          if (!oldHealthSeen.isCompleted) oldHealthSeen.complete();
          await oldHealthGate.future;
          return AsrHttpResult(statusCode: 200, body: utf8.encode('{}'));
        }
        return realHttp.get(uri, bearer: bearer);
      },
    );
    final logs = <String>[];
    final service = _buildService(
      httpClient: client,
      settingsSaver: blockingSaver,
      logs: logs,
    );
    await service.loadSettings();
    expect(service.settings.baseUrl, _oldUrl);
    expect(service.health.value, AsrServiceHealth.stopped);

    // 保存卡在 settingsSaver 里；此时 probe 用内存里的 old.example 开始。
    final saveFuture = service.applySettings(_candidate(newServer.baseUrl));
    await saveStarted.future;
    final probeFuture = service.probe();
    await oldHealthSeen.future.timeout(const Duration(seconds: 5));
    expect(service.health.value, AsrServiceHealth.starting);

    // 保存先提交，然后才放行 old.example 的 /health：在途 prepare 必须作废。
    saveGate.complete();
    final saved = await saveFuture;
    expect(saved.ok, isTrue);
    expect(saved.settings.baseUrl, newServer.baseUrl);
    expect(await _settingsJson(), containsPair('baseUrl', newServer.baseUrl));
    expect(
      service.health.value,
      isNot(AsrServiceHealth.ready),
      reason: '保存提交后不得发布/保留 old.example 的 ready',
    );
    expect(
      service.healthDetail.value,
      isNot(contains('ASR 服务可用')),
      reason: '旧 URL 的可用文案不得在新配置提交后出现',
    );

    oldHealthGate.complete();
    final availability = await probeFuture;
    expect(
      availability.available,
      isFalse,
      reason: '这次 probe 属于旧配置，必须显式失败而不是发布旧 transport',
    );
    expect(availability.reason, contains('请重新保存设置'));
    expect(service.health.value, AsrServiceHealth.unavailable);
    expect(service.healthDetail.value, contains('请重新保存设置'));
    expect(
      client.gets.where((get) => get.uri.host == 'old.example').length,
      1,
      reason: '只允许那次被作废的 /health；不得继续探测 old.example 的 /v1/models',
    );
    expect(newServer.requests, isEmpty, reason: '作废的 probe 不得探测新 URL');

    // start 不得复用任何旧缓存：必须对新 URL 发 /health（至少一项）才允许 ready。
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'start 必须对新 URL 真正探测后才 ready',
    );
    expect(newServer.getPaths, containsAll(<String>['/health', '/v1/models']));
    expect(newServer.requests, isNotEmpty, reason: '不得出现 ready 而新 URL 0 请求');
    expect(
      client.gets.where((get) => get.uri.host == 'old.example').length,
      1,
      reason: 'start 不得再请求 old.example',
    );
    for (final headers in newServer.requestHeaders) {
      expect(headers['authorization'], <String>[
        'Bearer $_oldKey',
      ], reason: '仅改 URL 的保存必须沿用原 Key');
    }
    expect(logs.any((line) => line.contains(_oldKey)), isFalse);
    expect(logs.any((line) => line.contains(_newKey)), isFalse);
  });

  test('⑪ pending 时 startTake 不得复活 auto 降级的 batch', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    addTearDown(server.close);
    addTearDown(tap.close);
    final settings = AsrSettings(
      enabled: true,
      baseUrl: server.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefFile,
      mode: AsrMode.auto,
      chunkSeconds: 60,
      timeoutMs: 3000,
    );
    final store = _PersistedButUnconfirmedStore(
      backendValue: AsrSecretBackend.file,
      initial: _oldKey,
    );
    final logs = <String>[];
    final service = _buildService(
      settingsLoader: () async => settings,
      secretStore: store,
      pcmPort: tap.port,
      logs: logs,
    );
    await service.loadSettings();
    expect((await service.probe()).available, isTrue);
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: '初始 ready',
    );

    service.startTake(411, fileId: 41);
    await waitUntil(() => server.streams.isNotEmpty, reason: 'take A 的 WS');
    final session = server.streams.single;
    await session.started.future.timeout(const Duration(seconds: 3));

    // 掉线 + 3 次重连全部被拒 → session_lost：health=failed 且 auto 已记录
    // “下一 take 可复活 batch”。
    server.maxStreamSessions = 1;
    server.wsRejectStatus = 503;
    await session.close();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.failed,
      timeout: const Duration(seconds: 10),
      reason: '重连 3 次耗尽 → failed',
    );
    expect(service.healthDetail.value, contains('重连 3 次失败'));

    // 一次“Key 已落盘但未确认”的保存：journal/pending，内存配置不提交。
    final failed = await service.applySettings(settings, apiKey: _newKey);
    expect(failed.ok, isFalse);
    expect(failed.message, contains('请重试'));
    expect(await _journalExists(), isTrue);

    final requestsBefore = server.requests.length;
    final streamsBefore = server.streams.length;
    final acceptedBefore = tap.acceptedCount;
    service.startTake(412, fileId: 42);
    // 若走了 auto 降级分支，health 会同步变成 ready；这里必须仍是 failed。
    expect(
      service.health.value,
      AsrServiceHealth.failed,
      reason: 'pending 时不得走 auto 降级分支把 batch 复活为 ready',
    );
    expect(service.healthDetail.value, contains('重连 3 次失败'));
    expect(server.requests.length, requestsBefore);
    expect(server.streams.length, streamsBefore);
    expect(server.transcriptionRequests, 0);
    expect(tap.acceptedCount, acceptedBefore);
    // 负向断言的有界观察窗口：给任何错误建立的异步连接一个出现机会。
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tap.acceptedCount, acceptedBefore, reason: '不得为被拒绝的 take 建 PcmTap');
    expect(server.requests.length, requestsBefore);
    expect(server.transcriptionRequests, 0);
    expect(logs.any((line) => line.contains(_newKey)), isFalse);
    expect(logs.any((line) => line.contains(_oldKey)), isFalse);
  });

  test('⑫ pending 时已排队 take 在 ready 回调里被 _beginTake 丢弃', () async {
    final server = await FakeAsrServer.start();
    final tap = await FakePcmTap.start();
    addTearDown(server.close);
    addTearDown(tap.close);
    final settings = AsrSettings(
      enabled: true,
      baseUrl: server.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefFile,
      mode: AsrMode.stream,
      chunkSeconds: 60,
      timeoutMs: 3000,
    );
    final store = _PersistedButUnconfirmedStore(
      backendValue: AsrSecretBackend.file,
      initial: _oldKey,
    );
    Completer<void>? probeGate;
    Completer<void>? probeGateStarted;
    final client = RecordingHttpClient(
      onGet: (uri, bearer) async {
        final gate = probeGate;
        if (gate != null) {
          probeGateStarted?.complete();
          await gate.future;
        }
        return AsrHttpResult(statusCode: 200, body: utf8.encode('{}'));
      },
    );
    final logs = <String>[];
    final service = _buildService(
      settingsLoader: () async => settings,
      secretStore: store,
      httpClient: client,
      pcmPort: tap.port,
      logs: logs,
    );
    await service.loadSettings();
    expect((await service.probe()).available, isTrue);
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: '初始 ready',
    );

    service.startTake(511, fileId: 51);
    await waitUntil(() => server.streams.isNotEmpty, reason: 'take A 的 WS');
    final sessionA = server.streams.single;
    await sessionA.started.future.timeout(const Duration(seconds: 3));
    await waitUntil(() => tap.acceptedCount >= 1, reason: 'take A 的 PcmTap');

    // 对照：health=starting（probe 卡在 /health）时 startTake 会排队，
    // 随后 ready 回调会真正 flush 出会话——证明下面的“没有会话”不是因为
    // 队列路径本身失效。
    probeGate = Completer<void>();
    probeGateStarted = Completer<void>();
    final probeFuture1 = service.probe();
    await probeGateStarted.future.timeout(const Duration(seconds: 5));
    await waitUntil(
      () => service.health.value == AsrServiceHealth.starting,
      reason: 'probe 期间 starting',
    );
    service.startTake(512, fileId: 52);
    sessionA.sendReady();
    await waitUntil(
      () => server.streams.length == 2,
      reason: '排队的 take 必须被 flush 成会话',
    );
    final sessionB = server.streams[1];
    await sessionB.started.future.timeout(const Duration(seconds: 3));
    expect(sessionB.startToken, 512, reason: '对照证明排队/flush 路径有效');
    probeGate.complete();
    probeGate = null;
    probeGateStarted = null;
    expect((await probeFuture1).available, isTrue);

    service.stopTake(512);
    await sessionB.stopped.future.timeout(const Duration(seconds: 3));

    // 正式：同样的排队 + ready 回调，但保存已是 pending。
    probeGate = Completer<void>();
    probeGateStarted = Completer<void>();
    final probeFuture2 = service.probe();
    await probeGateStarted.future.timeout(const Duration(seconds: 5));
    await waitUntil(
      () => service.health.value == AsrServiceHealth.starting,
      reason: '第二次 probe 期间 starting',
    );
    service.startTake(513, fileId: 53);
    final failed = await service.applySettings(settings, apiKey: _newKey);
    expect(failed.ok, isFalse);
    expect(await _journalExists(), isTrue);

    final requestsBefore = server.requests.length;
    final acceptedBefore = tap.acceptedCount;
    final streamsBefore = server.streams.length;
    sessionA.sendReady();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'ready 回调必须被处理（_flushPendingTakes 已执行）',
    );
    expect(server.streams.length, streamsBefore, reason: '_beginTake 不得开会话');
    expect(
      server.streams.every((item) => item.startToken != 513),
      isTrue,
      reason: '不得出现 token 513 的 WS 会话',
    );
    expect(server.requests.length, requestsBefore);
    expect(server.transcriptionRequests, 0);
    expect(tap.acceptedCount, acceptedBefore);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.streams.length, streamsBefore, reason: '给异步连接一个窗口，仍不得出现新会话');
    expect(tap.acceptedCount, acceptedBefore);
    expect(server.transcriptionRequests, 0);

    probeGate.complete();
    probeGate = null;
    final blocked = await probeFuture2;
    expect(blocked.available, isFalse, reason: '并发保存后这次 probe 必须 fail-closed');
    expect(blocked.reason, contains('请重新保存设置'));
    expect(logs.any((line) => line.contains(_newKey)), isFalse);
    expect(logs.any((line) => line.contains(_oldKey)), isFalse);
  });

  test('⑬ journal 父目录不可搜索：clear 返回 false 且 marker 仍在', () async {
    if (_skipUnlessDirectoryPermissionsEnforced()) return;
    final journal = const AsrSecretSaveJournal();
    expect(await journal.mark(op: 'clear', targetRef: 'file0600'), isTrue);
    final parent = _journalFile.parent;
    final before = await _journalFile.readAsString();

    Process.runSync('chmod', ['000', parent.path]);
    try {
      if (_journalFile.existsSync()) {
        markTestSkipped('directory permissions not enforced on this host');
        return;
      }
      expect(await journal.clear(), isFalse, reason: '无法删除时不得报告成功');
    } finally {
      Process.runSync('chmod', ['700', parent.path]);
    }

    expect(await _journalFile.exists(), isTrue, reason: '清除失败后 marker 必须仍在');
    expect(await _journalFile.readAsString(), before);
    expect(
      await File('${_journalFile.path}.tmp').exists(),
      isFalse,
      reason: 'mark 的 tmp 必须已改名，不得残留',
    );
    expect(await journal.clear(), isTrue, reason: '权限恢复后必须能真正清理');
    expect(await _journalFile.exists(), isFalse);
  });
}

Future<void> _resetRoot() async {
  for (final path in <String>[
    _settingsFile.path,
    '${_settingsFile.path}.tmp',
    '${_settingsFile.path}.bak',
    _keyFile.path,
    '${_keyFile.path}.tmp',
    '${_keyFile.path}.probe',
    _journalFile.path,
    '${_journalFile.path}.tmp',
  ]) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      await File(path).delete();
    }
  }
  final logs = Directory('${_root.root.path}/Library');
  if (await logs.exists()) await logs.delete(recursive: true);
}
