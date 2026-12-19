// 保存事务（asr_settings.json × API Key 后端 × 持久 journal）的对抗测试。
//
// 被测契约（journal 语义，**没有**旧 Key 回滚）：
//   1. 带 Key 操作的保存先原子写入 `asr_secret_save.json`（内容只有
//      `{version:1, op, targetRef}`，绝不含 Key）；
//   2. 设置文件先落盘，此时 Key 后端完全未动；
//   3. 设置写失败 → Key 后端从未被触碰，本次 journal 尽力清除；
//   4. Key 写/清无法确认 → 设置文件已落盘、journal 保留、内存配置不提交，
//      新后端不删除、不回滚；probe/start 在发任何请求前 fail-closed；
//   5. 只有带 Key 操作且 Key + journal 都确认成功，才算 ok=true；
//      journal 清理失败时配置/Key 已提交但 ok=false，pending 继续阻止请求；
//   6. pending 时只改设置（无 Key 操作）一律拒绝，且不能清 journal。
//
// 覆盖：
//   ① 设置保存失败 → Key 后端完全没动（内容/mtime 不变），旧 Key 仍只发往
//      旧 URL，journal 已清理；
//   ②a Key 写入未确认 → settings 已落盘、journal 存在、pending，probe/start
//      0 请求，新 Key 留在新后端（不删、不回滚），无 Key 的保存被拒；
//   ②b Key 清除未确认 → settings 已保存为 ref=null、旧 Key 仍在后端、
//      journal 阻止 probe/start；
//   ③ ② 之后带 Key 重试成功 → journal 清除，新 Key + 新 URL 生效；
//   ④ clearKey 未确认后“重启”（新 AsrService 实例）→ journal 重新加载，
//      旧 Key 未删、settings ref=null、probe/start 0 请求；
//   ⑤ journal 清理失败 → 配置/Key 已提交但 ok=false，pending 阻止请求；
//      所有失败文案不再声称“已恢复原 API Key 状态”；
//   ⑥ 正常保存与 ref 映射 → Keychain / 0600 文件各写各的后端，JSON/日志/
//      文案不含 Key，重启后只读 ref 指定的后端；
//   ⑦ 仅改 URL 的正常保存不重写 Key；未知 ref 读取/清除都 fail-closed；
//   ⑧ 生产日志文件（soundcore-asr.log）不含 Key；
//   ⑨ URL-only 保存期间启动的 probe 仍在旧 URL 上：保存提交后该 probe 必须
//      作废，不得发布旧 endpoint 的 transport；随后 start 重新探测新 URL；
//   ⑩ URL-only 保存完成后 start 必须重新探测新 URL，不得复用旧 transport；
//   ⑪ clear 未确认后重启再 clear：按 journal 的 targetRef 真正删除旧后端，
//      不得因为 settings 已 ref=null 就跳过，随后匿名 probe 解封。
//
// 全部使用真实 `AsrSettingsStore` + 隔离 AppPaths 根目录；HTTP 侧用
// `RecordingHttpClient`（old.example 不可解析）或 loopback `FakeAsrServer`
// （证明请求真的发出、Authorization 正确 / 或被完全抑制）。并发交错用
// Completer gate 控制（settings saver / 在途 GET），没有 sleep 赌时序。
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
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';

const MethodChannel _keychainChannel = MethodChannel(
  KeychainAsrSecretStore.channelName,
);

const String _oldUrl = 'http://old.example';
const String _newUrl = 'http://new.example';
const String _oldKey = 'sk-old-atomicity';
const String _newKey = 'sk-new-atomicity';
const String _retryKey = 'sk-retry-atomicity';

// 实现里的四条新文案（逐字断言，防止将来退回带“回滚/已恢复”的旧契约）。
const String _pendingSaveBlocked = '上次 ASR 保存未完成，请重新填写 API Key 或清除后重试';
const String _keyUnconfirmed = 'API Key 保存状态待确认，请重试';
const String _probePending = 'API Key 状态待确认，请重新保存设置';
const String _journalClearFailed = '配置已保存，但保存状态未清理，请重试';

late AppTestRoot _root;
late File _settingsFile;
late File _keyFile;
late File _journalFile;
late File _logFile;

Directory? _blocker;

/// Writes the same JSON [AsrSettingsStore.loadSettings] reads under the
/// isolated root.
Future<void> _writeSettingsFile(AsrSettings settings) async {
  await _settingsFile.parent.create(recursive: true);
  await _settingsFile.writeAsString(jsonEncode(settings.toJson()));
}

FileAsrSecretStore _fileStore() =>
    FileAsrSecretStore(fileResolver: () async => _keyFile);

/// A reachable probe answer; the recorder keeps every URI/bearer so the test
/// can prove which host received which key.
RecordingHttpClient _recordingClient() => RecordingHttpClient(
  onGet: (uri, bearer) async =>
      AsrHttpResult(statusCode: 200, body: utf8.encode('{}')),
);

const AsrSettings _oldFileSettings = AsrSettings(
  enabled: true,
  baseUrl: _oldUrl,
  apiKeyRef: AsrSettings.apiKeyRefFile,
  mode: AsrMode.batch,
);

/// Makes `AsrSettingsStore.saveSettings` fail deterministically: the atomic
/// writer's `<settings>.tmp` path becomes a directory, so `writeAsString`
/// throws before the old file can be truncated.
Future<void> _blockSettingsSave() async {
  await _releaseSettingsSave();
  final blocker = Directory('${_settingsFile.path}.tmp');
  await blocker.create(recursive: true);
  _blocker = blocker;
}

Future<void> _releaseSettingsSave() async {
  final blocker = _blocker;
  _blocker = null;
  if (blocker != null && await blocker.exists()) {
    await blocker.delete(recursive: true);
  }
}

Future<Map<String, dynamic>> _settingsJson() async =>
    jsonDecode(await _settingsFile.readAsString()) as Map<String, dynamic>;

/// The journal is present exactly while a save may still be in flight.
Future<void> _expectJournal(bool present, {String? reason}) async {
  expect(await _journalFile.exists(), present, reason: reason);
  expect(
    await File('${_journalFile.path}.tmp').exists(),
    isFalse,
    reason: 'journal 的 tmp 不得残留',
  );
}

/// A transaction failure must never claim the old key state was restored.
void _expectNoRestoreClaim(String message) {
  expect(message, isNot(contains('已恢复')), reason: '旧回滚文案必须消失：$message');
  expect(message, isNot(contains('恢复原')), reason: '旧回滚文案必须消失：$message');
  expect(message, isNot(contains('回滚')), reason: '旧回滚文案必须消失：$message');
}

void _expectNoKeyCopy(String message, Iterable<String> secrets) {
  for (final secret in secrets.toSet()) {
    expect(message, isNot(contains(secret)), reason: '文案不得包含 $secret');
  }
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
  expect(
    offenders,
    isEmpty,
    reason: '除显式允许的 0600 Key 文件外不得出现明文 Key（$offenders）',
  );
}

/// Test double for the macOS Keychain MethodChannel.
class _KeychainHarness {
  final List<MethodCall> calls = <MethodCall>[];
  String? secret;

  /// Models a `set` that stored the value but whose reply never arrived
  /// (Keychain timeout): the harness keeps the value, the caller sees failure.
  bool failSetAfterStore = false;

  /// Models `delete` failing (interaction not allowed / timeout).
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
              secret = (call.arguments as Map)['value'] as String;
              if (failSetAfterStore) {
                throw PlatformException(
                  code: 'errSecInteractionNotAllowed',
                  message: 'set result unconfirmed by test',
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

/// Journal that keeps the real marker on `mark` but fails every `clear`,
/// the only failure mode a black-box test cannot trigger with the real file
/// system (deleting needs parent-directory write permission, which the
/// settings file in the same directory also needs).
class _JournalClearFail extends AsrSecretSaveJournal {
  const _JournalClearFail(this.inner);

  final AsrSecretSaveJournal inner;

  @override
  Future<bool> exists() => inner.exists();

  @override
  Future<bool> mark({required String op, String? targetRef}) =>
      inner.mark(op: op, targetRef: targetRef);

  @override
  Future<bool> clear() async => false;
}

/// One-shot gate: [reach] signals it was reached and waits for [release].
///
/// Used to hold a settings save or an in-flight probe GET open while the test
/// performs the concurrent step, instead of sleeping on a timer.
class _Gate {
  final Completer<void> _entered = Completer<void>();
  final Completer<void> _released = Completer<void>();

  Future<void> get entered => _entered.future;

  Future<void> reach() async {
    if (!_entered.isCompleted) _entered.complete();
    await _released.future;
  }

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

/// Real atomic saver behind a gate. [applySettings] blocks inside
/// `_settingsSaver` until [release], so the test can run a concurrent probe
/// while the URL-only save has not committed its settings file yet.
class _GatedSettingsSaver {
  _GatedSettingsSaver(this._delegate);

  final AsrSettingsSaver _delegate;
  final _Gate _gate = _Gate();

  Future<void> get entered => _gate.entered;

  void release() => _gate.release();

  Future<void> call(AsrSettings settings) async {
    await _gate.reach();
    await _delegate(settings);
  }
}

AsrService _newService({
  required List<String> logs,
  AsrHttpClient? httpClient,
  FileAsrSecretStore? fileStore,
  MethodChannel? keychainChannel,
  AsrSecretSaveJournal? saveJournal,
  AsrSettingsSaver? settingsSaver,
}) {
  return AsrService.forTesting(
    settingsLoader: AsrSettingsStore.loadSettings,
    settingsSaver: settingsSaver ?? AsrSettingsStore.saveSettings,
    httpClient: httpClient,
    fileStore: fileStore,
    keychainChannel: keychainChannel,
    saveJournal: saveJournal,
    logSink: logs.add,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // fake_async's binding replaces HttpClient with a mock that answers 400.
  // The loopback FakeAsrServer cases below need the real implementation.
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_save_atomicity_');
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
    _journalFile = File(
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        AsrSecretSaveJournal.fileName,
      ),
    );
    _logFile = File(
      p.join(_root.root.path, 'Library', 'Logs', 'soundcore-asr.log'),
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
    for (final path in <String>[
      _settingsFile.path,
      '${_settingsFile.path}.tmp',
      '${_settingsFile.path}.bak',
      _keyFile.path,
      '${_keyFile.path}.tmp',
      '${_keyFile.path}.probe',
      _journalFile.path,
      '${_journalFile.path}.tmp',
      _logFile.path,
    ]) {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      } else if (type != FileSystemEntityType.notFound) {
        await File(path).delete();
      }
    }
  });

  tearDown(() async {
    await _releaseSettingsSave();
    await AsrSettingsStore.debugDrainPendingWrites();
  });

  test('① 设置保存失败：Key 后端完全没动，旧 Key 仍只发往旧 URL', () async {
    await _writeSettingsFile(_oldFileSettings);
    final oldBytes = await _settingsFile.readAsBytes();
    final fileStore = _fileStore();
    expect(await fileStore.write(_oldKey), isTrue);
    final keyStatBefore = await _keyFile.stat();

    final client = _recordingClient();
    final logs = <String>[];
    final service = _newService(
      httpClient: client,
      fileStore: fileStore,
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.settings, _oldFileSettings);

    await _blockSettingsSave();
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
    expect(failed.message, contains('配置保存失败'));
    expect(failed.message, contains('请重试'));
    expect(
      failed.message,
      isNot(contains(_pendingSaveBlocked)),
      reason: '本次失败之前没有 pending，不应带 pending 文案',
    );
    _expectNoRestoreClaim(failed.message);
    _expectNoKeyCopy(failed.message, <String>[_oldKey, _newKey]);

    expect(service.settings, _oldFileSettings, reason: '失败不得提交 _settings');
    expect(
      await _keyFile.readAsString(),
      _oldKey,
      reason: '设置写失败时 Key 后端必须完全没有被触碰',
    );
    expect(
      (await _keyFile.stat()).modified,
      keyStatBefore.modified,
      reason: 'Key 文件的 mtime 不得变化',
    );
    expect(
      await File('${_keyFile.path}.tmp').exists(),
      isFalse,
      reason: 'Key 后端不得留下半写文件',
    );
    expect(await _settingsFile.readAsBytes(), oldBytes, reason: '旧 JSON 不得改动');
    await _expectJournal(false, reason: '本次尝试的 journal 必须已清理');

    await AsrSettingsStore.debugDrainPendingWrites();
    await _releaseSettingsSave();

    final availability = await service.probe();
    expect(availability.available, isTrue);
    expect(client.gets, isNotEmpty);
    expect(
      client.gets.every((get) => get.uri.host == 'old.example'),
      isTrue,
      reason: '旧配置的 probe 只能发往 old.example：${client.gets}',
    );
    expect(
      client.gets.every((get) => get.bearer == _oldKey),
      isTrue,
      reason: 'probe 必须使用未被触碰的 sk-old：${client.gets}',
    );
    expect(
      client.gets.any((get) => get.bearer == _newKey),
      isFalse,
      reason: '设置写失败后新 Key 绝不能被发往旧 URL',
    );
    expect(client.gets.any((get) => get.uri.host == 'new.example'), isFalse);
    expect(service.healthDetail.value, isNot(contains(_newKey)));
    expect(service.healthDetail.value, isNot(contains(_oldKey)));

    expect(
      logs.any((line) => line.contains(_oldKey) || line.contains(_newKey)),
      isFalse,
      reason: 'ASR 日志不得出现 Key 明文',
    );
    final text = await _settingsFile.readAsString();
    expect(text, isNot(contains(_oldKey)));
    expect(text, isNot(contains(_newKey)));
    expect((await _settingsJson()).containsKey('apiKey'), isFalse);
    expect((await _settingsJson())['apiKeyRef'], AsrSettings.apiKeyRefFile);
    await _expectNoSecretsOnDisk(
      <String>[_oldKey, _newKey],
      allowedFiles: <String>{_keyFile.path},
    );
  });

  test('②a Key 写入未确认：settings 已落盘、journal 阻止请求且不删新后端', () async {
    final oldServer = await FakeAsrServer.start();
    final newServer = await FakeAsrServer.start();
    addTearDown(oldServer.close);
    addTearDown(newServer.close);

    final old = AsrSettings(
      enabled: true,
      baseUrl: oldServer.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefFile,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(old);
    final fileStore = _fileStore();
    expect(await fileStore.write(_oldKey), isTrue);

    // The Keychain stores the new value but the platform reply never arrives.
    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..failSetAfterStore = true
      ..install();
    addTearDown(keychain.dispose);
    final logs = <String>[];
    final service = _newService(
      fileStore: fileStore,
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.settings, old);

    const candidate = AsrSettings(
      enabled: true,
      baseUrl: _newUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    final applied = await service.applySettings(
      candidate.copyWith(baseUrl: newServer.baseUrl),
      apiKey: _newKey,
    );
    expect(applied.ok, isFalse);
    expect(applied.message, _keyUnconfirmed);
    _expectNoRestoreClaim(applied.message);
    _expectNoKeyCopy(applied.message, <String>[_oldKey, _newKey]);

    // The settings file was written before the key backend was touched.
    final savedJson = await _settingsJson();
    expect(savedJson['baseUrl'], newServer.baseUrl);
    expect(savedJson['apiKeyRef'], AsrSettings.apiKeyRefKeychain);
    expect(savedJson.containsKey('apiKey'), isFalse);
    expect(await _settingsFile.readAsString(), isNot(contains(_newKey)));

    // Unconfirmed means "might have landed": keep it, never delete/roll back.
    expect(keychain.callsTo('set'), 1);
    expect(keychain.secret, _newKey, reason: '新后端不得删除，也不得回滚');
    expect(keychain.callsTo('delete'), 0, reason: 'journal 语义下没有任何回滚删除');
    expect(
      await _keyFile.readAsString(),
      _oldKey,
      reason: '旧 ref 的 0600 文件不得被新 ref 的保存触碰',
    );

    // In-memory state is not committed; the journal stays.
    expect(service.settings, old, reason: 'Key 未确认时不得提交内存配置');
    await _expectJournal(true, reason: 'Key 写未确认必须保留 journal');
    final journalText = await _journalFile.readAsString();
    expect(journalText, contains('"version"'));
    expect(journalText, isNot(contains(_oldKey)));
    expect(journalText, isNot(contains(_newKey)));

    final availability = await service.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, _probePending);
    expect(service.health.value, AsrServiceHealth.unavailable);
    expect(service.healthDetail.value, _probePending);
    expect(oldServer.requests, isEmpty, reason: 'blocked probe 不得发请求');
    expect(newServer.requests, isEmpty);

    service.start();
    await waitUntil(
      () =>
          service.health.value == AsrServiceHealth.unavailable &&
          service.healthDetail.value == _probePending,
      reason: 'blocked start 必须落到 unavailable/状态待确认',
    );
    expect(oldServer.requests, isEmpty, reason: 'blocked start 不得发请求');
    expect(newServer.requests, isEmpty);

    // A settings-only save cannot resolve an unresolved key operation.
    final savedBytes = await _settingsFile.readAsBytes();
    final plain = await service.applySettings(
      AsrSettings(
        enabled: true,
        baseUrl: newServer.baseUrl,
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
        mode: AsrMode.batch,
      ),
    );
    expect(plain.ok, isFalse);
    expect(plain.message, _pendingSaveBlocked);
    _expectNoRestoreClaim(plain.message);
    expect(
      await _settingsFile.readAsBytes(),
      savedBytes,
      reason: '被拒绝的保存不得改设置',
    );
    await _expectJournal(true, reason: '无 Key 操作不能清 journal');
    expect(keychain.callsTo('set'), 1, reason: '被拒绝的保存不得写 Key');
    expect(oldServer.requests, isEmpty);
    expect(newServer.requests, isEmpty);
    expect(
      logs.any((line) => line.contains(_oldKey) || line.contains(_newKey)),
      isFalse,
    );
    await _expectNoSecretsOnDisk(
      <String>[_oldKey, _newKey],
      allowedFiles: <String>{_keyFile.path},
    );
  });

  test('②b Key 清除未确认：settings ref 已清空、旧 Key 留在后端、journal 阻止请求', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);

    final old = AsrSettings(
      enabled: true,
      baseUrl: server.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(old);

    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..failDelete = true
      ..install();
    addTearDown(keychain.dispose);
    final logs = <String>[];
    final service = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.settings, old);

    final failed = await service.applySettings(
      AsrSettings(enabled: true, baseUrl: server.baseUrl, mode: AsrMode.batch),
      clearKey: true,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, _keyUnconfirmed);
    _expectNoRestoreClaim(failed.message);
    _expectNoKeyCopy(failed.message, <String>[_oldKey]);

    final savedJson = await _settingsJson();
    expect(
      savedJson.containsKey('apiKeyRef'),
      isFalse,
      reason: 'settings 已先落盘为 ref=null',
    );
    expect(savedJson['baseUrl'], server.baseUrl);
    expect(keychain.callsTo('delete'), 1, reason: '清除必须尝试对应后端');
    expect(keychain.secret, _oldKey, reason: '清除未确认时旧 Key 仍必须在后端，不得假装已删除');
    expect(service.settings, old, reason: 'Key 未确认不得提交内存配置');
    await _expectJournal(true, reason: 'Key 清除未确认必须保留 journal');

    final availability = await service.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, _probePending);
    expect(service.health.value, AsrServiceHealth.unavailable);
    expect(service.healthDetail.value, _probePending);
    expect(
      keychain.callsTo('get'),
      0,
      reason: 'journal pending 时不得读取任何 Key 后端',
    );
    expect(server.requests, isEmpty, reason: 'blocked probe 不得发请求');

    service.start();
    await waitUntil(
      () =>
          service.health.value == AsrServiceHealth.unavailable &&
          service.healthDetail.value == _probePending,
      reason: 'blocked start 必须落到 unavailable/状态待确认',
    );
    expect(server.requests, isEmpty, reason: 'blocked start 不得发请求');
    expect(logs.any((line) => line.contains(_oldKey)), isFalse);
    await _expectNoSecretsOnDisk(<String>[_oldKey]);
  });

  test('③ pending 时仅改设置被拒；带 Key 重试成功清除 journal，新 Key+URL 生效', () async {
    final oldServer = await FakeAsrServer.start();
    final newServer = await FakeAsrServer.start();
    addTearDown(oldServer.close);
    addTearDown(newServer.close);

    final old = AsrSettings(
      enabled: true,
      baseUrl: oldServer.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(old);

    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..failSetAfterStore = true
      ..install();
    addTearDown(keychain.dispose);
    final logs = <String>[];
    final service = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();

    final candidate = AsrSettings(
      enabled: true,
      baseUrl: newServer.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    final blocked = await service.applySettings(candidate, apiKey: _newKey);
    expect(blocked.ok, isFalse);
    expect(blocked.message, _keyUnconfirmed);
    await _expectJournal(true);

    final pendingBytes = await _settingsFile.readAsBytes();
    final plain = await service.applySettings(candidate);
    expect(plain.ok, isFalse);
    expect(plain.message, _pendingSaveBlocked);
    expect(await _settingsFile.readAsBytes(), pendingBytes);
    await _expectJournal(true);
    expect(oldServer.requests, isEmpty);
    expect(newServer.requests, isEmpty);

    // Retry with a key operation: this is the only way out of pending.
    keychain.failSetAfterStore = false;
    final retried = await service.applySettings(candidate, apiKey: _retryKey);
    expect(retried.ok, isTrue, reason: '一次未确认不得卡死后续保存');
    expect(retried.settings.baseUrl, newServer.baseUrl);
    expect(retried.settings.apiKeyRef, AsrSettings.apiKeyRefKeychain);
    expect(retried.message, contains('已保存'));
    expect(retried.message, contains('Keychain'));
    _expectNoRestoreClaim(retried.message);
    _expectNoKeyCopy(retried.message, <String>[_oldKey, _newKey, _retryKey]);
    expect(keychain.secret, _retryKey);
    expect(keychain.callsTo('delete'), 0, reason: '重试成功也不得删除任何后端');
    await _expectJournal(false, reason: '确认成功必须清除 journal');
    expect(service.settings, retried.settings);

    await AsrSettingsStore.debugDrainPendingWrites();
    final json = await _settingsJson();
    expect(json['baseUrl'], newServer.baseUrl);
    expect(json['apiKeyRef'], AsrSettings.apiKeyRefKeychain);
    final text = await _settingsFile.readAsString();
    for (final secret in <String>[_oldKey, _newKey, _retryKey]) {
      expect(text, isNot(contains(secret)));
    }

    final availability = await service.probe();
    expect(availability.available, isTrue);
    expect(availability.reason, isNull);
    expect(service.healthDetail.value, isNot(contains(_probePending)));
    expect(newServer.requests, isNotEmpty, reason: '重试后必须真的探测新 URL');
    expect(oldServer.requests, isEmpty, reason: '旧 URL 不应再收到请求');
    expect(newServer.getPaths, containsAll(<String>['/health', '/v1/models']));
    expect(newServer.sawStreamRequest, isFalse, reason: 'batch 模式不得开 WS');
    for (final headers in newServer.requestHeaders) {
      expect(headers['authorization'], <String>[
        'Bearer $_retryKey',
      ], reason: '新请求必须使用重试保存的新 Key');
    }
    expect(
      newServer.requestHeaders.any(
        (headers) => (headers['authorization'] ?? const <String>[]).any(
          (value) => value.contains(_oldKey) || value.contains(_newKey),
        ),
      ),
      isFalse,
    );

    final requestsBeforeStart = newServer.requests.length;
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'journal 清除后 start 应复用探测结果进入 ready',
    );
    expect(
      newServer.requests.length,
      requestsBeforeStart,
      reason: 'start 复用 probe 的传输决策，不应重复请求',
    );
    expect(
      logs.any(
        (line) =>
            line.contains(_oldKey) ||
            line.contains(_newKey) ||
            line.contains(_retryKey),
      ),
      isFalse,
      reason: 'success/failure logs must never contain a key',
    );
    await _expectNoSecretsOnDisk(<String>[_oldKey, _newKey, _retryKey]);
  });

  test('④ clearKey 未确认后重启：journal 重新加载，旧 Key 未删、ref=null、0 请求', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);

    final old = AsrSettings(
      enabled: true,
      baseUrl: server.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(old);

    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..failDelete = true
      ..install();
    addTearDown(keychain.dispose);
    final logs = <String>[];

    final first = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    await first.loadSettings();
    final failed = await first.applySettings(
      AsrSettings(enabled: true, baseUrl: server.baseUrl, mode: AsrMode.batch),
      clearKey: true,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, _keyUnconfirmed);
    await _expectJournal(true);
    expect(keychain.secret, _oldKey);
    // Simulate a process restart: the in-memory pending flag is gone, only the
    // durable journal remains.
    await first.dispose();

    final second = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(second.dispose);
    await second.loadSettings();
    expect(second.settings.apiKeyRef, isNull, reason: 'settings 已保存为 ref=null');
    expect(second.health.value, AsrServiceHealth.stopped);
    await _expectJournal(true, reason: '重启后 journal 仍必须存在');

    final getsBeforeProbe = keychain.callsTo('get');
    final availability = await second.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, _probePending);
    expect(second.health.value, AsrServiceHealth.unavailable);
    expect(second.healthDetail.value, _probePending);
    expect(
      keychain.callsTo('get'),
      getsBeforeProbe,
      reason: 'journal pending 时不得读取 Key 后端',
    );
    expect(server.requests, isEmpty, reason: 'ref=null 也必须被 journal 挡住');

    second.start();
    await waitUntil(
      () =>
          second.health.value == AsrServiceHealth.unavailable &&
          second.healthDetail.value == _probePending,
      reason: '重启后的 blocked start 必须落到 unavailable/状态待确认',
    );
    expect(server.requests, isEmpty);
    expect(keychain.secret, _oldKey, reason: '旧 Key 不得被删除');
    expect(keychain.callsTo('delete'), 1, reason: '只有首次尝试的那次 delete');

    final plain = await second.applySettings(
      AsrSettings(enabled: true, baseUrl: server.baseUrl, mode: AsrMode.batch),
    );
    expect(plain.ok, isFalse);
    expect(plain.message, _pendingSaveBlocked);
    _expectNoRestoreClaim(plain.message);
    await _expectJournal(true);
    final savedJson = await _settingsJson();
    expect(savedJson.containsKey('apiKeyRef'), isFalse);
    expect(server.requests, isEmpty);
    expect(logs.any((line) => line.contains(_oldKey)), isFalse);
    await _expectNoSecretsOnDisk(<String>[_oldKey]);
  });

  test('⑤ journal 清理失败：配置/Key 已提交但 ok=false，pending 阻止请求', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);

    final old = AsrSettings(
      enabled: true,
      baseUrl: _oldUrl,
      apiKeyRef: AsrSettings.apiKeyRefFile,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(old);
    final fileStore = _fileStore();
    expect(await fileStore.write(_oldKey), isTrue);

    final logs = <String>[];
    final service = _newService(
      fileStore: fileStore,
      saveJournal: const _JournalClearFail(AsrSecretSaveJournal()),
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();

    final candidate = AsrSettings(
      enabled: true,
      baseUrl: server.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefFile,
      mode: AsrMode.batch,
    );
    final failed = await service.applySettings(candidate, apiKey: _newKey);
    expect(failed.ok, isFalse);
    expect(failed.message, _journalClearFailed);
    _expectNoRestoreClaim(failed.message);
    _expectNoKeyCopy(failed.message, <String>[_oldKey, _newKey]);

    // settings and key were both confirmed before the marker cleanup failed.
    expect(failed.settings.baseUrl, server.baseUrl);
    expect(service.settings.baseUrl, server.baseUrl, reason: '已确认的配置已提交');
    expect(await _keyFile.readAsString(), _newKey);
    final json = await _settingsJson();
    expect(json['baseUrl'], server.baseUrl);
    expect(json['apiKeyRef'], AsrSettings.apiKeyRefFile);
    await _expectJournal(true, reason: 'clear 失败必须把 marker 留在磁盘上');

    final availability = await service.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, _probePending);
    expect(service.healthDetail.value, _probePending);
    expect(server.requests, isEmpty, reason: 'journal 未清理时 0 请求');

    service.start();
    await waitUntil(
      () =>
          service.health.value == AsrServiceHealth.unavailable &&
          service.healthDetail.value == _probePending,
      reason: 'journal 未清理时 start 必须 fail-closed',
    );
    expect(server.requests, isEmpty);
    expect(
      logs.any((line) => line.contains(_oldKey) || line.contains(_newKey)),
      isFalse,
    );
    await _expectNoSecretsOnDisk(
      <String>[_oldKey, _newKey],
      allowedFiles: <String>{_keyFile.path},
    );
  });

  test('⑥ 正常保存与 ref 映射：Keychain/0600 各写各的后端，重启后只读 ref 后端', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);

    final keychain = _KeychainHarness()..install();
    addTearDown(keychain.dispose);
    final logs = <String>[];
    final service = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();

    const candidateKeychain = AsrSettings(
      enabled: true,
      baseUrl: _newUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    final keychainSave = await service.applySettings(
      candidateKeychain.copyWith(baseUrl: server.baseUrl),
      apiKey: _newKey,
    );
    expect(keychainSave.ok, isTrue);
    expect(keychainSave.settings.apiKeyRef, AsrSettings.apiKeyRefKeychain);
    expect(keychainSave.message, contains('Keychain'));
    _expectNoRestoreClaim(keychainSave.message);
    _expectNoKeyCopy(keychainSave.message, <String>[_newKey]);
    expect(keychain.secret, _newKey);
    expect(keychain.callsTo('set'), 1);
    expect(
      await _keyFile.exists(),
      isFalse,
      reason: 'ref=keychain 不得写 0600 文件',
    );
    await _expectJournal(false);
    await AsrSettingsStore.debugDrainPendingWrites();

    var json = await _settingsJson();
    expect(json['apiKeyRef'], AsrSettings.apiKeyRefKeychain);
    expect(json.containsKey('apiKey'), isFalse);
    expect(await _settingsFile.readAsString(), isNot(contains(_newKey)));

    final availability = await service.probe();
    expect(availability.available, isTrue);
    expect(server.getPaths, containsAll(<String>['/health', '/v1/models']));
    for (final headers in server.requestHeaders) {
      expect(headers['authorization'], <String>['Bearer $_newKey']);
    }
    expect(
      keychain.callsTo('get'),
      0,
      reason: '本次保存已确认并缓存 Key，探测无需重读；按 ref 读取由重启实例验证',
    );

    // Switch the ref to the 0600 file backend: the write goes there only.
    final candidateFile = candidateKeychain.copyWith(
      baseUrl: server.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefFile,
    );
    final fileSave = await service.applySettings(
      candidateFile,
      apiKey: _retryKey,
    );
    expect(fileSave.ok, isTrue);
    expect(fileSave.settings.apiKeyRef, AsrSettings.apiKeyRefFile);
    expect(fileSave.message, contains('0600'));
    expect(await _keyFile.readAsString(), _retryKey);
    expect(keychain.secret, _newKey, reason: '写 ref=file0600 不得删除或改写 Keychain');
    await _expectJournal(false);
    await AsrSettingsStore.debugDrainPendingWrites();
    json = await _settingsJson();
    expect(json['apiKeyRef'], AsrSettings.apiKeyRefFile);
    expect(await _settingsFile.readAsString(), isNot(contains(_retryKey)));

    // A fresh instance reads exactly the backend named by apiKeyRef.
    final restarted = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(restarted.dispose);
    await restarted.loadSettings();
    expect(restarted.settings.apiKeyRef, AsrSettings.apiKeyRefFile);
    final keychainGetsBefore = keychain.callsTo('get');
    final headersBefore = server.requestHeaders.length;
    final restartedAvailability = await restarted.probe();
    expect(restartedAvailability.available, isTrue);
    expect(
      keychain.callsTo('get'),
      keychainGetsBefore,
      reason: 'ref=file0600 时连 Keychain 的 get 都不应发生',
    );
    final restartedHeaders = server.requestHeaders.skip(headersBefore).toList();
    expect(restartedHeaders, isNotEmpty);
    for (final headers in restartedHeaders) {
      expect(headers['authorization'], <String>['Bearer $_retryKey']);
    }

    expect(
      logs.any(
        (line) =>
            line.contains(_newKey) ||
            line.contains(_retryKey) ||
            line.contains('Bearer'),
      ),
      isFalse,
    );
    await _expectNoSecretsOnDisk(
      <String>[_newKey, _retryKey],
      allowedFiles: <String>{_keyFile.path},
    );
  });

  test('⑦ 仅改 URL 的正常保存不重写 Key；未知 ref 读取/清除都 fail-closed', () async {
    final oldServer = await FakeAsrServer.start();
    final newServer = await FakeAsrServer.start();
    addTearDown(oldServer.close);
    addTearDown(newServer.close);

    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..install();
    addTearDown(keychain.dispose);

    final initial = AsrSettings(
      enabled: true,
      baseUrl: oldServer.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(initial);
    final logs = <String>[];
    final service = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.settings, initial);

    final candidate = initial.copyWith(baseUrl: newServer.baseUrl);
    final saved = await service.applySettings(candidate);
    expect(saved.ok, isTrue);
    expect(saved.message, contains('已保存'));
    expect(saved.settings.apiKeyRef, AsrSettings.apiKeyRefKeychain);
    _expectNoRestoreClaim(saved.message);
    expect(keychain.callsTo('set'), 0, reason: '仅改 URL 不得重写 Key');
    expect(keychain.callsTo('delete'), 0);
    await _expectJournal(false, reason: '无 Key 操作的正常保存不建 journal');

    await AsrSettingsStore.debugDrainPendingWrites();
    final json = await _settingsJson();
    expect(json['baseUrl'], newServer.baseUrl);
    expect(json['apiKeyRef'], AsrSettings.apiKeyRefKeychain);
    expect(json.containsKey('apiKey'), isFalse);

    final availability = await service.probe();
    expect(availability.available, isTrue);
    expect(oldServer.requests, isEmpty, reason: '旧 URL 不应再收到请求');
    expect(newServer.getPaths, containsAll(<String>['/health', '/v1/models']));
    for (final headers in newServer.requestHeaders) {
      expect(headers['authorization'], <String>['Bearer $_oldKey']);
    }
    expect(keychain.callsTo('get'), greaterThan(0));

    // Unknown/legacy ref: never guess a backend, never send a request.
    const legacy = AsrSettings(
      enabled: true,
      baseUrl: _newUrl,
      apiKeyRef: 'legacy-store',
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(legacy.copyWith(baseUrl: newServer.baseUrl));
    await service.loadSettings();
    expect(service.settings.apiKeyRef, 'legacy-store');
    final requestsBefore = newServer.requests.length;
    final blocked = await service.probe();
    expect(blocked.available, isFalse);
    expect(blocked.reason, contains('不支持的 API Key 存储'));
    expect(service.health.value, AsrServiceHealth.unavailable);
    expect(newServer.requests.length, requestsBefore, reason: '未知 ref 不得发请求');

    final legacyBytes = await _settingsFile.readAsBytes();
    final clear = await service.applySettings(
      AsrSettings(
        enabled: true,
        baseUrl: newServer.baseUrl,
        mode: AsrMode.batch,
      ),
      clearKey: true,
    );
    expect(clear.ok, isFalse);
    expect(clear.message, contains('无法清除'));
    _expectNoRestoreClaim(clear.message);
    expect(await _settingsFile.readAsBytes(), legacyBytes);
    expect(keychain.callsTo('delete'), 0, reason: '未知 ref 不得猜后端去删');
    expect(keychain.secret, _oldKey);
    await _expectJournal(false, reason: '未知 ref 在 mark 之前就被拒绝');
    expect(
      logs.any(
        (line) =>
            line.contains(_oldKey) ||
            line.contains('legacy-store') && line.contains('sk-'),
      ),
      isFalse,
    );
  });

  test('⑧ 生产日志文件：保存失败日志与文案不含 Key，且不再声称回滚', () async {
    await _writeSettingsFile(_oldFileSettings);
    final defaultStore = FileAsrSecretStore();
    expect(await defaultStore.write(_oldKey), isTrue, reason: '默认 0600 文件在后端');

    // The production singleton keeps logSink=null, so its _log actually
    // appends to AppPaths.logsPath('soundcore-asr.log') under this root.
    final service = AsrService.instance;
    addTearDown(service.stop);
    await service.loadSettings();
    expect(service.settings, _oldFileSettings);

    await _blockSettingsSave();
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
    expect(failed.message, contains('配置保存失败'));
    _expectNoRestoreClaim(failed.message);
    _expectNoKeyCopy(failed.message, <String>[_oldKey, _newKey]);
    expect(service.healthDetail.value, isNot(contains(_oldKey)));
    expect(service.healthDetail.value, isNot(contains(_newKey)));
    expect(await _keyFile.readAsString(), _oldKey, reason: 'Key 后端未被触碰');
    await _expectJournal(false);

    await _releaseSettingsSave();
    await AsrSettingsStore.debugDrainPendingWrites();

    final logFile = service.logFile;
    expect(await logFile.exists(), isTrue, reason: 'Release 下日志必须落文件');
    final logText = await logFile.readAsString();
    expect(logText, contains('settings save failed'));
    expect(logText.toLowerCase(), contains('file0600'));
    expect(logText, isNot(contains(_oldKey)));
    expect(logText, isNot(contains(_newKey)));
    expect(logText, isNot(contains('Bearer')));
    expect(logText, isNot(contains('已恢复')));

    final text = await _settingsFile.readAsString();
    expect(text, isNot(contains(_oldKey)));
    expect(text, isNot(contains(_newKey)));
    expect((await _settingsJson()).containsKey('apiKey'), isFalse);
    await _expectNoSecretsOnDisk(
      <String>[_oldKey, _newKey],
      allowedFiles: <String>{_keyFile.path},
    );
  });

  test('⑨ URL-only 保存期间的在途 probe 作废，不发布旧 endpoint transport', () async {
    await _writeSettingsFile(_oldFileSettings);
    final fileStore = _fileStore();
    expect(await fileStore.write(_oldKey), isTrue);

    final saver = _GatedSettingsSaver(AsrSettingsStore.saveSettings);
    final probeGate = _Gate();
    final client = RecordingHttpClient(
      onGet: (uri, bearer) async {
        if (uri.host == 'old.example') await probeGate.reach();
        return AsrHttpResult(statusCode: 200, body: utf8.encode('{}'));
      },
    );
    final logs = <String>[];
    final service = _newService(
      httpClient: client,
      fileStore: fileStore,
      logs: logs,
      settingsSaver: saver.call,
    );
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.settings, _oldFileSettings);

    // Hold the URL-only save inside the settings write. The file is still the
    // old configuration, so the probe below captures old.example.
    final saveFuture = service.applySettings(
      _oldFileSettings.copyWith(baseUrl: _newUrl),
    );
    await saver.entered.timeout(const Duration(seconds: 5));
    expect(service.settings.baseUrl, _oldUrl);

    // The probe is now in flight against old.example, blocked in /health.
    final probeFuture = service.probe();
    await probeGate.entered.timeout(const Duration(seconds: 5));
    expect(client.gets.map((get) => get.uri.host), <String>[
      'old.example',
    ], reason: 'probe 必须先落在旧 endpoint 上');

    // Commit the URL-only save while the old probe is still in flight.
    saver.release();
    final saved = await saveFuture;
    expect(saved.ok, isTrue);
    expect(saved.settings.baseUrl, _newUrl);
    expect(service.settings.baseUrl, _newUrl);
    expect(await _keyFile.readAsString(), _oldKey, reason: 'URL-only 保存不改 Key');
    await _expectJournal(false, reason: 'URL-only 保存不建 journal');
    await AsrSettingsStore.debugDrainPendingWrites();
    final savedJson = await _settingsJson();
    expect(savedJson['baseUrl'], _newUrl);
    expect(savedJson.containsKey('apiKey'), isFalse);

    // The stale prepare must fail its epoch check, not publish old transport.
    probeGate.release();
    final availability = await probeFuture;
    expect(
      availability.available,
      isFalse,
      reason: '保存提交后，旧 endpoint 的探测结果必须作废',
    );
    expect(service.health.value, isNot(AsrServiceHealth.ready));

    final oldGets = client.gets
        .where((get) => get.uri.host == 'old.example')
        .toList();
    expect(
      oldGets,
      hasLength(1),
      reason: 'probe 必须在 /health 之后停止，不能在旧 URL 上继续 /v1/models：$oldGets',
    );
    expect(oldGets.single.uri.path, '/health');
    expect(oldGets.single.bearer, _oldKey);

    // start() must not reuse a transport prepared for old.example: with a stale
    // `_transportPrepared` it would turn ready without any new request.
    final getsBeforeStart = client.gets.length;
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'start 必须重新探测新 URL 后才能 ready',
    );
    final startedGets = client.gets.sublist(getsBeforeStart);
    expect(startedGets, isNotEmpty, reason: 'start 若复用旧 transport 缓存就不会发任何请求');
    expect(
      startedGets.every((get) => get.uri.host == 'new.example'),
      isTrue,
      reason: 'start 只能探测新 endpoint：$startedGets',
    );
    expect(
      startedGets.map((get) => get.uri.path).toSet(),
      containsAll(<String>['/health', '/v1/models']),
    );
    expect(
      startedGets.every((get) => get.bearer == _oldKey),
      isTrue,
      reason: 'URL-only 保存沿用同一个 Key',
    );
    expect(client.gets.any((get) => get.bearer == _newKey), isFalse);
    expect(
      client.gets.where((get) => get.uri.host == 'old.example'),
      hasLength(1),
      reason: '保存提交后旧 URL 不得再收到任何请求',
    );
    expect(
      logs.any((line) => line.contains(_oldKey) || line.contains(_newKey)),
      isFalse,
      reason: 'ASR 日志不得出现 Key 明文',
    );
  });

  test('⑩ URL-only 保存完成后 start 必须重新探测新 URL，不得直接 ready', () async {
    final oldServer = await FakeAsrServer.start();
    final newServer = await FakeAsrServer.start();
    addTearDown(oldServer.close);
    addTearDown(newServer.close);

    final initial = AsrSettings(
      enabled: true,
      baseUrl: oldServer.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(initial);
    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..install();
    addTearDown(keychain.dispose);
    final logs = <String>[];
    final service = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(service.dispose);
    await service.loadSettings();

    // Establish a cached transport for old.example first; the save must
    // invalidate it, not leave start() reusing it.
    final probed = await service.probe();
    expect(probed.available, isTrue);
    expect(oldServer.getPaths, containsAll(<String>['/health', '/v1/models']));
    final oldRequestsAfterProbe = oldServer.requests.length;
    expect(oldRequestsAfterProbe, greaterThanOrEqualTo(2));
    for (final headers in oldServer.requestHeaders) {
      expect(headers['authorization'], <String>['Bearer $_oldKey']);
    }

    final saved = await service.applySettings(
      initial.copyWith(baseUrl: newServer.baseUrl),
    );
    expect(saved.ok, isTrue);
    expect(saved.settings.baseUrl, newServer.baseUrl);
    expect(keychain.callsTo('set'), 0, reason: '仅改 URL 不得重写 Key');
    expect(keychain.callsTo('delete'), 0);
    await _expectJournal(false);
    await AsrSettingsStore.debugDrainPendingWrites();
    final json = await _settingsJson();
    expect(json['baseUrl'], newServer.baseUrl);
    expect(json['apiKeyRef'], AsrSettings.apiKeyRefKeychain);
    expect(json.containsKey('apiKey'), isFalse);
    expect(newServer.requests, isEmpty, reason: '保存本身不探测新 URL');
    expect(
      oldServer.requests.length,
      oldRequestsAfterProbe,
      reason: '保存本身不得访问旧 URL',
    );

    service.start();
    expect(
      service.health.value,
      isNot(AsrServiceHealth.ready),
      reason: 'start 必须异步探测，不能直接宣称 ready',
    );
    expect(newServer.requests, isEmpty);
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'start 必须重新探测新 URL 后才能 ready',
    );
    expect(
      newServer.getPaths,
      containsAll(<String>['/health', '/v1/models']),
      reason: '新 URL 必须收到重新探测的请求',
    );
    expect(
      oldServer.requests.length,
      oldRequestsAfterProbe,
      reason: '不得复用旧 URL 的 transport 缓存再回旧 URL 探测',
    );
    for (final headers in newServer.requestHeaders) {
      expect(headers['authorization'], <String>['Bearer $_oldKey']);
    }
    expect(
      newServer.requestHeaders.any(
        (headers) => (headers['authorization'] ?? const <String>[]).any(
          (value) => value.contains(_newKey),
        ),
      ),
      isFalse,
    );
    expect(
      logs.any((line) => line.contains(_oldKey) || line.contains(_newKey)),
      isFalse,
      reason: 'ASR 日志不得出现 Key 明文',
    );
  });

  test('⑪ clear 未确认后重启再 clear：按 journal targetRef 删除旧后端并解封', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);

    final old = AsrSettings(
      enabled: true,
      baseUrl: server.baseUrl,
      apiKeyRef: AsrSettings.apiKeyRefKeychain,
      mode: AsrMode.batch,
    );
    await _writeSettingsFile(old);

    final keychain = _KeychainHarness()
      ..secret = _oldKey
      ..failDelete = true
      ..install();
    addTearDown(keychain.dispose);
    final logs = <String>[];

    final first = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    await first.loadSettings();
    final failed = await first.applySettings(
      AsrSettings(enabled: true, baseUrl: server.baseUrl, mode: AsrMode.batch),
      clearKey: true,
    );
    expect(failed.ok, isFalse);
    expect(failed.message, _keyUnconfirmed);
    expect(keychain.secret, _oldKey, reason: '清除未确认时旧 Key 必须仍在');
    expect(keychain.callsTo('delete'), 1);
    expect((await _settingsJson()).containsKey('apiKeyRef'), isFalse);
    await _expectJournal(true, reason: '清除未确认必须保留 journal');

    // The journal carries the only surviving description of the backend the
    // failed clear targeted; after a restart the settings ref is already null.
    final pendingJournal =
        jsonDecode(await _journalFile.readAsString()) as Map<String, dynamic>;
    expect(pendingJournal['version'], 1);
    expect(pendingJournal['op'], AsrSecretSaveRecord.opClear);
    expect(pendingJournal['targetRef'], AsrSettings.apiKeyRefKeychain);
    expect(await _journalFile.readAsString(), isNot(contains(_oldKey)));
    expect(server.requests, isEmpty, reason: '清除失败前没有 probe 请求');

    await first.dispose();

    // Simulate a process restart: only the durable journal survives.
    keychain.failDelete = false;
    final second = _newService(
      fileStore: _fileStore(),
      keychainChannel: _keychainChannel,
      logs: logs,
    );
    addTearDown(second.dispose);
    await second.loadSettings();
    expect(second.settings.apiKeyRef, isNull, reason: 'settings 已保存为 ref=null');
    expect(second.health.value, AsrServiceHealth.stopped);
    await _expectJournal(true, reason: '重启后 journal 仍必须存在');

    final blocked = await second.probe();
    expect(blocked.available, isFalse);
    expect(blocked.reason, _probePending);
    expect(server.requests, isEmpty, reason: 'pending 时不得发请求');
    expect(keychain.callsTo('get'), 0, reason: 'pending 时不得读取 Key 后端');

    // A settings-only save is still refused; only a key operation can resolve
    // the marker.
    final plain = await second.applySettings(
      AsrSettings(enabled: true, baseUrl: server.baseUrl, mode: AsrMode.batch),
    );
    expect(plain.ok, isFalse);
    expect(plain.message, _pendingSaveBlocked);
    await _expectJournal(true);

    final cleared = await second.applySettings(
      AsrSettings(enabled: true, baseUrl: server.baseUrl, mode: AsrMode.batch),
      clearKey: true,
    );
    expect(
      cleared.ok,
      isTrue,
      reason: '重试必须按 journal targetRef 真正删除，而不是跳过删除只清 journal',
    );
    expect(cleared.message, contains('已清除 API Key'));
    expect(cleared.message, contains('Keychain'));
    expect(cleared.settings.apiKeyRef, isNull);
    expect(cleared.backend, AsrSecretBackend.keychain);
    expect(keychain.secret, isNull, reason: '旧 Keychain 项必须被真正删除');
    expect(keychain.callsTo('delete'), 2, reason: '第一次失败 + 第二次成功删除');
    await _expectJournal(false, reason: '确认删除后 journal 必须清除');
    await AsrSettingsStore.debugDrainPendingWrites();
    expect((await _settingsJson()).containsKey('apiKeyRef'), isFalse);
    expect(await _settingsFile.readAsString(), isNot(contains(_oldKey)));

    // Clearing the key must also unblock preparation: the service is now
    // anonymous, and neither the old Key nor a Keychain read may reappear.
    final after = await second.probe();
    expect(after.available, isTrue);
    expect(second.health.value, AsrServiceHealth.stopped);
    expect(server.getPaths, containsAll(<String>['/health', '/v1/models']));
    expect(server.requests, isNotEmpty);
    for (final headers in server.requestHeaders) {
      expect(
        headers.containsKey('authorization'),
        isFalse,
        reason: '无 Key 解封后必须匿名探测：$headers',
      );
    }
    expect(keychain.callsTo('get'), 0, reason: 'ref=null 时不得读取 Keychain');
    expect(
      logs.any((line) => line.contains(_oldKey)),
      isFalse,
      reason: 'ASR 日志不得出现 Key 明文',
    );
  });
}
