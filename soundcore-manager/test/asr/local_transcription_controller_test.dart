// Controller 合同的「本地录音事后转写」：真实 RecorderController + 隔离的
// App 根目录 + 注入的 AsrService/HTTP/SecretStore。
//
// 覆盖：成功双写 byPath/byFileId 并严格落盘、失败/取消不覆盖旧稿、
// 未配置/地址无效/加密/无法识别编号的守卫、单任务并发（含 open 未完成
// 窗口）与窄信号进度、覆盖写 bump revision（旧译文不再显示、不写 take
// token）、只阻塞同一录音的 rename/delete、WAV 清理预览/执行、
// asrConfigured 延迟加载通知、doneUnpersisted、转写库读取失败、
// dispose 期间取消、model/language/timeout 透传。
//
// 全程不建 socket（AsrService.forTesting 显式 pcmPort: 0 且从不 startTake）、
// 不碰真实 Keychain（注入 RecordingSecretStore）、不访问网络
// （RecordingHttpClient）。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;
late Directory _settingsDir;

const String _baseUrl = 'http://127.0.0.1:9';
const AsrSettings _settings = AsrSettings(
  baseUrl: _baseUrl,
  apiKeyRef: AsrSettings.apiKeyRefKeychain,
  chunkSeconds: 1,
  timeoutMs: 7000,
  model: 'test-model',
  language: 'zh',
);

Future<void> _until(
  bool Function() done, {
  String? reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(reason ?? 'condition was not reached in time');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Wipes every on-disk artifact the previous test may have left behind.
Future<void> _resetLocalState() async {
  final type = FileSystemEntity.typeSync(_root.transcriptsFile.path);
  if (type == FileSystemEntityType.directory) {
    Directory(_root.transcriptsFile.path).deleteSync(recursive: true);
  } else if (type == FileSystemEntityType.file) {
    File(_root.transcriptsFile.path).deleteSync();
  }
  final temporary = File('${_root.transcriptsFile.path}.tmp');
  if (temporary.existsSync()) temporary.deleteSync();
  if (_exports.existsSync()) {
    _exports.deleteSync(recursive: true);
  }
  _exports.createSync(recursive: true);
}

String _writeWav(int fileId, {int frames = 2}) {
  final path = p.join(_exports.path, '$fileId.wav');
  File(path).writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  return path;
}

Future<void> _seedTranscripts({
  required String path,
  required int fileId,
  required String text,
  required int revision,
  String? translationText,
}) async {
  await TranscriptStore.save(
    byPath: {path: text},
    byFileId: {fileId: text},
    aliasesByPath: const {},
    aliasesByFileId: const {},
    metadata: {
      'file:$fileId': TranscriptMetadata(
        provider: SttProvider.soniox,
        sourceLanguage: 'zh',
        revision: revision,
      ),
    },
    translations: translationText == null
        ? const {}
        : {
            'file:$fileId': RecordingTranslation(
              text: translationText,
              sourceLanguage: 'zh',
              targetLanguage: 'en',
              provider: SttProvider.apple,
              sourceRevision: revision,
            ),
          },
  );
}

/// The seeded draft and its metadata/translation must be exactly unchanged.
Future<void> _expectDraftUnchanged(
  RecorderController controller,
  String path,
  int fileId,
) async {
  expect(controller.transcriptForPath(path), '旧稿');
  expect(controller.transcriptForFileId(fileId), '旧稿');
  final stored = await TranscriptStore.load();
  expect(stored.byPath[path], '旧稿');
  expect(stored.byFileId[fileId], '旧稿');
  expect(stored.metadata['file:$fileId']?.revision, 0);
  expect(
    controller
        .recordingView(RecordingReference(fileId: fileId, path: path))
        .translation,
    isNotNull,
  );
}

RecorderController _controller({
  required AsrService asr,
  bool loadPersistedState = false,
  Future<OpusSampleVerdict> Function(String)? opusSampleProbe,
  bool autoDispose = true,
}) {
  final controller = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: loadPersistedState,
    asrService: asr,
    persistedDeviceLoader: () async =>
        (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: opusSampleProbe ?? (_) async => OpusSampleVerdict.ok,
  );
  if (autoDispose) addTearDown(controller.dispose);
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_opt06_controller_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_opt06_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _exports = _root.exportsDir;
    await _resetLocalState();
  });

  test('成功转写同步写 byPath/byFileId 并严格持久化', () async {
    const fileId = 2001;
    final path = _writeWav(fileId, frames: 2);
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => '你好',
    );
    final secret = RecordingSecretStore(initial: 'sk-test');
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: secret,
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '你好');
    expect(outcome.message, '已转写文字稿');
    expect(c.transcriptForPath(path), '你好');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], '你好');
    expect(stored.byFileId[fileId], '你好');
    expect(http.uploads, hasLength(1));
    expect(http.uploads.single.bearer, 'sk-test');
    expect(
      http.uploads.single.wav.length,
      44 + 1280,
      reason: '2 帧 48k → 1280 B 16k + 44 B 头',
    );
    expect(asr.startTakeTokens, isEmpty, reason: '本地转写绝不 startTake');
    expect(secret.writeCalls, 0, reason: '只读 Key，不写后端');
    expect(c.localTranscription.value, isNull);
  });

  test('失败/取消不覆盖已有文字稿', () async {
    const fileId = 2002;
    final path = _writeWav(fileId, frames: 2);
    await _seedTranscripts(
      path: path,
      fileId: fileId,
      text: '旧稿',
      revision: 0,
      translationText: '旧译文',
    );
    var mode = 'auth';
    final uploadStarted = Completer<void>();
    final release = Completer<void>();
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async {
        if (mode == 'auth') {
          throw const AsrTransportException(
            AsrTransportFailure.auth,
            'bad key',
          );
        }
        if (!uploadStarted.isCompleted) uploadStarted.complete();
        await release.future;
        return '不应保存';
      },
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(loadPersistedState: true, asr: asr);
    await c.loadAsrSettings();
    await c.transcriptsReady;

    final failed = await c.transcribeLocalExport(path);
    expect(failed.status, LocalTranscriptionStatus.failed);
    expect(failed.message, 'bad key');
    await _expectDraftUnchanged(c, path, fileId);

    mode = 'gated';
    final pending = c.transcribeLocalExport(path);
    await _until(() => uploadStarted.isCompleted, reason: '第一次上传开始');
    c.cancelLocalTranscription();
    release.complete();
    final cancelled = await pending;
    expect(cancelled.status, LocalTranscriptionStatus.cancelled);
    expect(cancelled.message, '已取消转写');
    await _expectDraftUnchanged(c, path, fileId);
    expect(c.localTranscription.value, isNull);
  });

  test('未配置 / 地址无效 / 加密 .opus.bin / 无法识别编号被拒绝', () async {
    // ① 未配置（空 baseUrl）。
    final http1 = RecordingHttpClient();
    final asr1 = _LocalAsr(
      settingsLoader: () async => const AsrSettings(),
      httpClient: http1,
    );
    addTearDown(asr1.dispose);
    final c1 = _controller(asr: asr1);
    await c1.loadAsrSettings();
    final first = await c1.transcribeLocalExport(_writeWav(2003));
    expect(first.status, LocalTranscriptionStatus.failed);
    expect(first.message, '未配置 ASR 服务地址');
    expect(http1.uploads, isEmpty);

    // ② 非法 scheme：即使 asrConfigured 为假，直接 API 也必须给出地址原因。
    final http2 = RecordingHttpClient();
    final asr2 = _LocalAsr(
      settingsLoader: () async =>
          const AsrSettings(baseUrl: 'ftp://127.0.0.1:9'),
      httpClient: http2,
    );
    addTearDown(asr2.dispose);
    final c2 = _controller(asr: asr2);
    await c2.loadAsrSettings();
    expect(c2.asrConfigured, isFalse);
    final second = await c2.transcribeLocalExport(_writeWav(2004));
    expect(second.status, LocalTranscriptionStatus.failed);
    expect(second.message, 'ASR 服务地址无效（仅支持 http/https/ws/wss）');
    expect(http2.uploads, isEmpty);

    // ③ `.opus.bin` 在打开文件前拒绝（文件不必存在）。
    final http3 = RecordingHttpClient();
    final asr3 = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http3,
    );
    addTearDown(asr3.dispose);
    final c3 = _controller(asr: asr3);
    final third = await c3.transcribeLocalExport(
      p.join(_exports.path, '2005.opus.bin'),
    );
    expect(third.status, LocalTranscriptionStatus.failed);
    expect(third.message, '加密未解密，无法转写');
    expect(http3.uploads, isEmpty);

    // ④ 文件名没有前导编号。
    final http4 = RecordingHttpClient();
    final asr4 = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http4,
    );
    addTearDown(asr4.dispose);
    final c4 = _controller(asr: asr4);
    final fourth = await c4.transcribeLocalExport('/tmp/recording.wav');
    expect(fourth.status, LocalTranscriptionStatus.failed);
    expect(fourth.message, '无法识别录音编号');
    expect(http4.uploads, isEmpty);

    for (final asr in [asr1, asr2, asr3, asr4]) {
      expect(asr.startTakeTokens, isEmpty);
    }
    for (final c in [c1, c2, c3, c4]) {
      expect(c.localTranscription.value, isNull);
    }
  });

  test('单任务并发（含 open 未完成窗口）与进度只走窄信号', () async {
    const fileId = 2006;
    final path = _writeWav(fileId);
    final gate = _GatedSecretStore(initial: 'sk-test');
    final uploadStarted = Completer<void>();
    final uploadGate = Completer<void>();
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async {
        if (!uploadStarted.isCompleted) uploadStarted.complete();
        await uploadGate.future;
        return '你好';
      },
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: gate,
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr);
    await c.loadAsrSettings();
    await c.transcriptsReady;
    // 让启动期的 `_loadAsrEnabled` 通知先排空，避免把它误记进用例计数。
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final progressValues = <LocalTranscriptionProgress?>[];
    c.localTranscription.addListener(
      () => progressValues.add(c.localTranscription.value),
    );
    var controllerNotifies = 0;
    c.addListener(() => controllerNotifies++);

    final first = c.transcribeLocalExport(path);
    await _until(
      () =>
          c.localTranscription.value != null &&
          c.localTranscription.value!.starting,
      reason: 'open 未完成时占位 starting',
    );
    final second = await c.transcribeLocalExport(path);
    expect(second.status, LocalTranscriptionStatus.failed);
    expect(second.message, '已有转写任务在进行');
    expect(controllerNotifies, 1, reason: '开始边沿只 notify 一次');

    gate.gate.complete();
    await _until(() => uploadStarted.isCompleted, reason: '上传开始');
    uploadGate.complete();
    final outcome = await first;

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '你好');
    expect(
      progressValues.length,
      greaterThanOrEqualTo(3),
      reason: 'starting → 进度 → null',
    );
    expect(
      controllerNotifies,
      2,
      reason: '开始边沿 + finally 各一次，逐块只写窄信号',
    );
    expect(c.localTranscription.value, isNull);
  });

  test('覆盖写 bump revision 使旧译文不再显示，且不写 take token', () async {
    const fileId = 2007;
    final path = _writeWav(fileId);
    await _seedTranscripts(
      path: path,
      fileId: fileId,
      text: '旧稿',
      revision: 0,
      translationText: '旧译文',
    );
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => '新稿',
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(loadPersistedState: true, asr: asr);
    await c.loadAsrSettings();
    await c.transcriptsReady;

    final reference = RecordingReference(fileId: fileId, path: path);
    expect(
      c.recordingView(reference).translation,
      isNotNull,
      reason: '启动加载完成后旧译文可见',
    );

    final outcome = await c.transcribeLocalExport(path);
    expect(outcome.status, LocalTranscriptionStatus.done);

    expect(c.recordingView(reference).translation, isNull);
    final stored = await TranscriptStore.load();
    expect(stored.metadata['file:$fileId']?.revision, 1);
    expect(
      stored.translations['file:$fileId']?.text,
      '旧译文',
      reason: '译文数据仍保留在本机，只是 revision 不匹配不再显示',
    );
    expect(c.asrFinalTokenFor(fileId), isNull);

    // 第二段：legacy 数据没有 metadata 时覆盖写不新建 metadata，译文仍为 null。
    const legacyId = 2008;
    final legacyPath = _writeWav(legacyId);
    final legacyHttp = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => 'legacy 新稿',
    );
    final legacyAsr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: legacyHttp,
    );
    addTearDown(legacyAsr.dispose);
    final legacy = _controller(loadPersistedState: true, asr: legacyAsr);
    await legacy.loadAsrSettings();
    await legacy.transcriptsReady;

    expect((await legacy.transcribeLocalExport(legacyPath)).status,
        LocalTranscriptionStatus.done);
    final storedAfter = await TranscriptStore.load();
    final legacyMeta = storedAfter.metadata['file:$legacyId'];
    expect(legacyMeta, isNotNull);
    expect(legacyMeta!.providerId, AsrProviderIds.openAi);
    expect(
      legacy
          .recordingView(
            RecordingReference(fileId: legacyId, path: legacyPath),
          )
          .translation,
      isNull,
    );
  });

  test('转写只阻塞同一录音的 rename/delete', () async {
    const fileId = 2009;
    const otherId = 2010;
    final path = _writeWav(fileId);
    final otherPath = _writeWav(otherId);
    final uploadStarted = Completer<void>();
    final uploadGate = Completer<void>();
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async {
        if (!uploadStarted.isCompleted) uploadStarted.complete();
        await uploadGate.future;
        return '你好';
      },
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr);
    await c.loadAsrSettings();
    c.exportedPaths = [path, otherPath];
    c.localPathsByFileId.addAll({fileId: path, otherId: otherPath});

    final pending = c.transcribeLocalExport(path);
    await _until(() => uploadStarted.isCompleted, reason: '开始上传');

    await expectLater(
      c.renameLocalExport(path, 'x'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('正在转写录音'),
        ),
      ),
    );
    final deleted = await c.deleteLocalExports([path]);
    expect(deleted.deleted, 0);
    expect(deleted.failed, hasLength(1));
    expect(deleted.failed.single, contains('正在转写录音'));

    final renamed = await c.renameLocalExport(otherPath, 'x');
    expect(renamed, isNot(otherPath), reason: '另一条录音不受转写门影响');
    expect(File(renamed).existsSync(), isTrue);

    uploadGate.complete();
    expect((await pending).status, LocalTranscriptionStatus.done);
  });

  test('WAV 清理预览排除正在转写的 WAV，旧计划在 execute 时逐项拒绝', () async {
    const fileId = 2011;
    const otherId = 2012;
    final pair = writeWavPair(_exports, fileId);
    final otherPair = writeWavPair(_exports, otherId);
    final uploadStarted = Completer<void>();
    final uploadGate = Completer<void>();
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async {
        if (!uploadStarted.isCompleted) uploadStarted.complete();
        await uploadGate.future;
        return '你好';
      },
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr);
    await c.loadAsrSettings();
    c.exportedPaths = [pair.wavPath, otherPair.wavPath];
    c.localPathsByFileId.addAll({
      fileId: pair.wavPath,
      otherId: otherPair.wavPath,
    });

    final oldPlan = await c.prepareWavCleanup();
    expect(
      oldPlan.candidates.map((candidate) => candidate.fileId).toSet(),
      {fileId, otherId},
    );

    final pending = c.transcribeLocalExport(pair.wavPath);
    await _until(() => uploadStarted.isCompleted, reason: '开始上传');

    final scan = await c.prepareWavCleanup();
    expect(
      scan.candidates.map((candidate) => candidate.fileId).toList(),
      [otherId],
      reason: '转写中的 WAV 不得出现在可清理候选中',
    );
    expect(
      scan.skips.any(
        (skip) =>
            skip.fileId == fileId &&
            skip.reason == WavCleanupSkipReason.recordingLocked,
      ),
      isTrue,
    );

    final outcome = await c.executeWavCleanup(
      oldPlan,
      selectedWavFileIds: {fileId},
    );
    expect(outcome.deleted, 0);
    expect(outcome.failed.single, contains('正在转写录音'));
    expect(File(pair.wavPath).existsSync(), isTrue);

    uploadGate.complete();
    expect((await pending).status, LocalTranscriptionStatus.done);
  });

  test('asrConfigured 反映已保存配置且在延迟加载后通知', () async {
    final asr = _DeferredLoadAsr();
    addTearDown(asr.dispose);
    final c = _controller(loadPersistedState: true, asr: asr);
    await _until(() => c.settingsReady, reason: 'settingsReady');
    await c.transcriptsReady;
    // 让其它启动通知先排空，避免把它们的 notify 误记成 ASR 的通知。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    var notifies = 0;
    c.addListener(() => notifies++);
    expect(c.asrConfigured, isFalse);

    asr.gate.complete();
    await _until(() => c.asrConfigured, reason: '延迟加载后 asrConfigured');
    await _until(
      () => notifies > 0,
      reason: 'enabled=false 的延迟加载分支也必须 notify（否则 UI 不刷新）',
    );
  });

  test('持久化失败保留内存文本并返回 doneUnpersisted', () async {
    const fileId = 2013;
    final path = _writeWav(fileId);
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => '你好',
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr);
    await c.loadAsrSettings();
    // 启动加载必须成功（文件不存在），随后再把同名目录放到落盘路径上：
    // 只有“写入”这一步失败，才能覆盖 doneUnpersisted 而不是读取失败守卫。
    await c.transcriptsReady;
    final transcripts = _root.transcriptsFile;
    if (transcripts.existsSync()) transcripts.deleteSync();
    // 同名目录占位：tmp → transcripts.json 的 rename 必失败。
    Directory(transcripts.path).createSync(recursive: true);
    // 启动期通知先排空，`notifies == 2` 才只统计本任务的首尾边沿。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    var notifies = 0;
    c.addListener(() => notifies++);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.doneUnpersisted);
    expect(outcome.message, '已转写但无法写入本地转写库，重启后可能丢失');
    expect(outcome.text, '你好');
    expect(c.transcriptForPath(path), '你好', reason: '内存文本必须保留');
    expect(c.localTranscription.value, isNull);
    expect(notifies, 2, reason: '开始 + finally 各一次');
  });

  test('转写库读取失败时拒绝转写（防止空表覆盖）', () async {
    const fileId = 2014;
    final path = _writeWav(fileId);
    final transcripts = _root.transcriptsFile;
    if (transcripts.existsSync()) transcripts.deleteSync();
    final original = Uint8List.fromList('{not valid json'.codeUnits);
    transcripts.writeAsBytesSync(original, flush: true);
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => '你好',
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(loadPersistedState: true, asr: asr);
    await c.loadAsrSettings();
    await c.transcriptsReady;

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, '无法读取本地转写，请重启应用后重试');
    expect(http.uploads, isEmpty);
    expect(transcripts.readAsBytesSync(), original, reason: '不得写回空表');
  });

  test('启动加载仍挂起时先 join 加载，读取失败则拒绝且不写盘', () async {
    const fileId = 2017;
    final path = _writeWav(fileId);
    final transcripts = _root.transcriptsFile;
    if (transcripts.existsSync()) transcripts.deleteSync();
    final original = Uint8List.fromList('{not valid json'.codeUnits);
    transcripts.writeAsBytesSync(original, flush: true);

    // Hold the startup load open; the controller is constructed with the gate
    // still pending, so `_transcriptsLoadFailed` is still the default false
    // when the transcription starts. Without joining the load, the task would
    // upload, then persist a table that never read the stored bytes.
    final gate = Completer<void>();
    TranscriptStore.debugLoadGate = gate;
    addTearDown(() => TranscriptStore.debugLoadGate = null);

    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => '你好',
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(loadPersistedState: true, asr: asr);
    await c.loadAsrSettings();
    // Deliberately do NOT await `transcriptsReady`: the gate is still closed.

    final pending = c.transcribeLocalExport(path);
    // The job claims its slot before joining the load, so the UI already
    // sees a starting job while the load is held.
    await _until(
      () => c.localTranscription.value?.starting ?? false,
      reason: '任务先占位',
    );
    gate.complete();

    final outcome = await pending;
    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, '无法读取本地转写，请重启应用后重试');
    expect(http.uploads, isEmpty, reason: '加载失败时不得上传');
    expect(transcripts.readAsBytesSync(), original, reason: '不得写回空表');
    expect(c.localTranscription.value, isNull);
  });

  test('dispose 期间转写以取消结束，晚到进度不抛', () async {
    const fileId = 2015;
    final path = _writeWav(fileId);
    final uploadStarted = Completer<void>();
    final uploadGate = Completer<void>();
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async {
        if (!uploadStarted.isCompleted) uploadStarted.complete();
        await uploadGate.future;
        return '你好';
      },
    );
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr, autoDispose: false);
    await c.loadAsrSettings();

    final pending = c.transcribeLocalExport(path);
    await _until(() => uploadStarted.isCompleted, reason: '开始上传');
    final before = <String, String>{...c.transcriptsByPath};
    c.dispose();
    uploadGate.complete();

    final outcome = await pending;
    expect(outcome.status, LocalTranscriptionStatus.cancelled);
    expect(c.transcriptsByPath, before);
  });

  test('model/language/timeout 透传自 open 时的 settings 快照', () async {
    const fileId = 2016;
    final path = _writeWav(fileId);
    final http = _CapturingHttpClient();
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(http.timeouts, [const Duration(seconds: 7)]);
    expect(http.uploads.single.model, 'test-model');
    expect(http.uploads.single.language, 'zh');
  });

  test('未保存的录音被拒绝转写时返回当前语言的提示（en）', () async {
    AppL10n.apply(const Locale('en'));
    addTearDown(() => AppL10n.apply(const Locale('zh')));
    final en = lookupAppLocalizations(const Locale('en'));
    const fileId = 2099;
    final path = _writeWav(fileId);
    final asr = _LocalAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: RecordingHttpClient(),
    );
    addTearDown(asr.dispose);
    final c = _controller(asr: asr);
    await c.loadAsrSettings();
    c
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: fileId,
      );

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, en.errorSaveThenRetry);
    expect(outcome.message, 'Try again after the recording is saved');
    expect(outcome.message, isNot('录音保存后再试'));
    expect(
      RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]').hasMatch(outcome.message),
      isFalse,
    );
    expect(c.localTranscription.value, isNull);
  });
}

/// Minimal BLE stand-in: no packets, no connection, no writes.
class _NoopBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}
}

/// Real [AsrService] with a silent log sink; records any take it is asked to
/// start so "local transcription never opens a live take" is assertable.
class _LocalAsr extends AsrService {
  _LocalAsr({
    super.settingsLoader,
    super.secretStore,
    super.httpClient,
  }) : super.forTesting(pcmPort: 0, logSink: _discardLog);

  static void _discardLog(String _) {}

  final List<int> startTakeTokens = <int>[];

  @override
  void startTake(int takeToken, {int? fileId}) {
    startTakeTokens.add(takeToken);
  }
}

/// Secret store whose first read is held until the gate opens (the
/// `openLocalTranscription` window).
class _GatedSecretStore extends RecordingSecretStore {
  _GatedSecretStore({super.initial});

  final Completer<void> gate = Completer<void>();

  @override
  Future<String?> read() async {
    await gate.future;
    return super.read();
  }
}

/// Records the `timeout` passed to `transcribeWav` (model/language are already
/// captured by [RecordingHttpClient.uploads]).
class _CapturingHttpClient extends RecordingHttpClient {
  _CapturingHttpClient()
    : super(onTranscribe: (_, _, _, _, _) async => '你好');

  final List<Duration> timeouts = <Duration>[];

  @override
  Future<String> transcribeWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String model,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    Object? abort,
  }) {
    timeouts.add(timeout);
    return super.transcribeWav(
      uri,
      wavBytes: wavBytes,
      bearer: bearer,
      model: model,
      language: language,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    );
  }
}

/// `loadSettings` blocked on a completer: the startup notify (`settingsReady`)
/// has already fired when it resolves, so only a notify inside the
/// `enabled == false` branch of `_loadAsrEnabled` can announce the loaded
/// configuration.
class _DeferredLoadAsr extends AsrService {
  _DeferredLoadAsr() : super.forTesting(pcmPort: 0, logSink: _discardLog);

  static void _discardLog(String _) {}

  final Completer<void> gate = Completer<void>();

  @override
  AsrSettings settings = const AsrSettings();

  @override
  Future<AsrSettings> loadSettings() async {
    await gate.future;
    settings = const AsrSettings(baseUrl: 'http://127.0.0.1:9');
    return settings;
  }
}
