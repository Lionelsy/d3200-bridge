// Stage 3 controller contract: activeOfflineAsrLabel, serial batch offline
// transcription (`transcribeLocalExports` + `cancelBatchTranscription`), and
// single-file device "Download & transcribe" (`downloadAndTranscribeDeviceFile`).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;
late Directory _settingsDir;
late Directory _profileDir;

const String _baseUrl = 'http://127.0.0.1:9';
const AsrSettings _settings = AsrSettings(
  baseUrl: _baseUrl,
  apiKeyRef: AsrSettings.apiKeyRefKeychain,
  chunkSeconds: 1,
  timeoutMs: 7000,
  model: 'test-model',
  language: 'zh',
);

Future<void> _resetLocalState() async {
  final type = FileSystemEntity.typeSync(_root.transcriptsFile.path);
  if (type == FileSystemEntityType.directory) {
    Directory(_root.transcriptsFile.path).deleteSync(recursive: true);
  } else if (type == FileSystemEntityType.file) {
    File(_root.transcriptsFile.path).deleteSync();
  }
  final tmp = File('${_root.transcriptsFile.path}.tmp');
  if (tmp.existsSync()) tmp.deleteSync();
  if (_exports.existsSync()) _exports.deleteSync(recursive: true);
  _exports.createSync(recursive: true);
}

String _writeWav(int fileId, {int frames = 2, String? suffix}) {
  final name = suffix == null ? '$fileId.wav' : '${fileId}_$suffix.wav';
  final path = p.join(_exports.path, name);
  File(path).writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  return path;
}

String _writeExactOpus(int fileId, {int frames = 8}) {
  final path = p.join(_exports.path, '$fileId.opus');
  File(path).writeAsBytesSync(opusPayload(frames), flush: true);
  return path;
}

class _NoopBle extends FakeBleServiceBase {
  _NoopBle({super.connectedFlag = false, this.listResponse});

  Map<int, int>? listResponse;

  @override
  Future<void> writeCommand(List<int> frame) async {
    final response = listResponse;
    if (response != null &&
        frame.length >= 7 &&
        frame[5] == RxCmd.transportTypeAlt &&
        frame[6] == RxCmd.fileListId) {
      Timer.run(() {
        if (packetController.isClosed) return;
        final data = ByteData(2 + response.length * 12 + 8);
        data.setUint16(0, response.length, Endian.little);
        var offset = 2;
        for (final entry in response.entries) {
          data.setUint32(offset, entry.key, Endian.little);
          offset += 4;
          data.setUint32(offset, entry.key + 1, Endian.little);
          offset += 4;
          data.setUint32(offset, entry.value, Endian.little);
          offset += 4;
        }
        packetController.add(
          DecodedPacket(
            raw: Uint8List(0),
            statusByte: 1,
            cmdType: RxCmd.transportTypeAlt,
            cmdId: RxCmd.fileListId,
            payload: data.buffer.asUint8List(),
          ),
        );
      });
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

AsrService _legacyAsr({
  required AsrHttpClient httpClient,
  AsrSettings settings = _settings,
}) {
  final service = AsrService.forTesting(
    settingsLoader: () async => settings,
    settingsSaver: (_) async {},
    secretStore: RecordingSecretStore(initial: 'sk-stage3'),
    httpClient: httpClient,
    pcmPort: 0,
    logSink: (_) {},
  );
  addTearDown(service.dispose);
  return service;
}

Future<AsrService> _profileAsr({
  required AsrProfile profile,
  AsrHttpClient? httpClient,
}) async {
  final file = File(
    p.join(
      _profileDir.path,
      'profiles_${profile.id}_${DateTime.now().microsecondsSinceEpoch}.json',
    ),
  );
  final store = AsrProfileStore(
    fileResolver: () async => file,
    legacyFileResolver: () async =>
        File(p.join(_profileDir.path, 'legacy_absent.json')),
  );
  await store.save(
    AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    ),
  );
  final memorySecrets = MemoryAsrSecretBundleStore();
  if (profile.secretRef != null) {
    await memorySecrets.write(const AsrSecretBundle(apiKey: 'sk-profile'));
  }
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    httpClient: httpClient,
    profileStore: store,
    profileTransaction: AsrProfileTransaction(profileStore: store),
    profileSecretStore: memorySecrets,
    pcmPort: 0,
    logSink: (_) {},
  );
  addTearDown(service.dispose);
  return service;
}

class _DownloadTestableController extends RecorderController {
  _DownloadTestableController({
    required AsrService asrService,
    _NoopBle? ble,
  }) : super(
         ble: ble ?? _NoopBle(connectedFlag: true),
         loadPersistedState: false,
         asrService: asrService,
         persistedDeviceLoader: () async =>
             (bound: false, device: null, info: null),
         audioProfileSink: (_) async {},
         opusSampleProbe: (_) async => OpusSampleVerdict.ok,
       );

  bool canDownloadOverride = true;
  bool markPullResult = true;
  int downloadCalls = 0;
  String? Function(OfflineFileEntry file)? onDownloadFile;

  @override
  bool get canDownloadOverBle => canDownloadOverride;

  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadCalls++;
    final produced = onDownloadFile?.call(file);
    if (produced != null) {
      localPathsByFileId[file.fileId] = produced;
      if (!exportedPaths.contains(produced)) {
        exportedPaths = [produced, ...exportedPaths];
      }
      errorMessage = null;
      if (markPullResult) {
        markManualPullSucceededForTesting();
      }
    } else {
      errorMessage = '下载失败：设备未响应';
    }
    notifyListeners();
  }
}

RecorderController _controller(AsrService asr) {
  final c = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: false,
    asrService: asr,
    persistedDeviceLoader: () async =>
        (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_stage3_ctrl_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_stage3_settings_',
    );
    _profileDir = await Directory.systemTemp.createTemp(
      'anker_stage3_profiles_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    for (final dir in [_settingsDir, _profileDir]) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _exports = _root.exportsDir;
    await _resetLocalState();
  });

  group('activeOfflineAsrLabel', () {
    test('returns null when ASR is not configured', () async {
      final asr = _legacyAsr(
        httpClient: RecordingHttpClient(),
        settings: const AsrSettings(),
      );
      final c = _controller(asr);
      await c.loadAsrSettings();
      expect(c.asrConfigured, isFalse);
      expect(c.activeOfflineAsrLabel, isNull);
    });

    test('resolves dedicated offline model for local engine profile', () async {
      final profile = AsrProfile(
        id: AsrLocalEngineProfile.profileId,
        label: '本地模型',
        provider: AsrProviderIds.inference,
        options: const <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
          AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
          AsrLocalEngineOptions.optionOfflineModelId: 'qwen3-asr-1.7b-8bit',
        },
      );
      final asr = await _profileAsr(profile: profile);
      final c = _controller(asr);
      await c.loadAsrProfiles();

      expect(c.asrConfigured, isTrue);
      expect(c.activeOfflineAsrLabel, '离线模型：Qwen3-ASR-1.7B');
    });

    test('returns cloud profile label or localized provider fallback', () async {
      final named = AsrProfile(
        id: 'p_cloud1',
        label: '我的 OpenAI 服务',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://api.openai.com/v1',
        secretRef: AsrSecretRefs.memory('p_cloud1'),
      );
      final asrNamed = await _profileAsr(profile: named);
      final cNamed = _controller(asrNamed);
      await cNamed.loadAsrProfiles();
      expect(cNamed.activeOfflineAsrLabel, '我的 OpenAI 服务');

      final unnamed = AsrProfile(
        id: 'p_cloud2',
        label: '   ',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://api.openai.com/v1',
        secretRef: AsrSecretRefs.memory('p_cloud2'),
      );
      final asrUnnamed = await _profileAsr(profile: unnamed);
      final cUnnamed = _controller(asrUnnamed);
      await cUnnamed.loadAsrProfiles();
      expect(
        cUnnamed.activeOfflineAsrLabel,
        AppL10n.current.settingsAsrProviderOpenAi,
      );
    });
  });

  group('transcribeLocalExports', () {
    test('runs serially, deduplicates input, publishes progress and persists', () async {
      final pathA = _writeWav(3001, suffix: '早会');
      final pathB = _writeWav(3002, suffix: '复盘');
      var call = 0;
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          call++;
          return '转写结果-$call';
        },
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _controller(asr);
      await c.loadAsrSettings();
      c.exportedPaths = [pathA, pathB];
      c.localPathsByFileId[3001] = pathA;
      c.localPathsByFileId[3002] = pathB;

      final observedProgress = <BatchProgress>[];
      c.addListener(() {
        final progress = c.batchProgress;
        if (progress != null &&
            (observedProgress.isEmpty ||
                observedProgress.last.index != progress.index ||
                observedProgress.last.label != progress.label)) {
          observedProgress.add(progress);
        }
      });

      final outcome = await c.transcribeLocalExports([pathA, pathA, pathB]);

      expect(outcome.transcribed, 2);
      expect(outcome.skipped, 0);
      expect(outcome.failed, isEmpty);
      expect(outcome.remainingPaths, isEmpty);
      expect(outcome.cancelled, isFalse);
      expect(c.batchTranscriptionActive, isFalse);
      expect(c.batchTranscriptionCancelRequested, isFalse);
      expect(c.batchProgress, isNull);
      expect(observedProgress, hasLength(2));
      expect(observedProgress[0].kind, BatchProgressKind.localTranscribe);
      expect(observedProgress[0].index, 1);
      expect(observedProgress[0].total, 2);
      expect(observedProgress[0].label, '早会');
      expect(observedProgress[1].index, 2);
      expect(observedProgress[1].total, 2);
      expect(observedProgress[1].label, '复盘');

      expect(c.transcriptForPath(pathA), '转写结果-1');
      expect(c.transcriptForPath(pathB), '转写结果-2');
      final stored = await TranscriptStore.load();
      expect(stored.byPath[pathA], '转写结果-1');
      expect(stored.byPath[pathB], '转写结果-2');
    });

    test('skips existing when overwriteExisting is false and overwrites when true', () async {
      final pathA = _writeWav(3011, suffix: '已有稿');
      final pathB = _writeWav(3012, suffix: '未转写');
      var call = 0;
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          call++;
          return '新稿-$call';
        },
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _controller(asr);
      await c.loadAsrSettings();
      c.exportedPaths = [pathA, pathB];
      c.localPathsByFileId[3011] = pathA;
      c.localPathsByFileId[3012] = pathB;
      c.transcriptsByPath[pathA] = '旧文字稿';
      c.transcriptsByFileId[3011] = '旧文字稿';

      final skipRun = await c.transcribeLocalExports(
        [pathA, pathB],
        overwriteExisting: false,
      );
      expect(skipRun.transcribed, 1);
      expect(skipRun.skipped, 1);
      expect(skipRun.failed, isEmpty);
      expect(skipRun.remainingPaths, isEmpty);
      expect(skipRun.cancelled, isFalse);
      expect(c.transcriptForPath(pathA), '旧文字稿');
      expect(c.transcriptForPath(pathB), '新稿-1');

      final overwriteRun = await c.transcribeLocalExports(
        [pathA, pathB],
        overwriteExisting: true,
      );
      expect(overwriteRun.transcribed, 2);
      expect(overwriteRun.skipped, 0);
      expect(overwriteRun.failed, isEmpty);
      expect(overwriteRun.remainingPaths, isEmpty);
      expect(c.transcriptForPath(pathA), '新稿-2');
      expect(c.transcriptForPath(pathB), '新稿-3');
    });

    test('mid-batch cancel stops active item and preserves completed transcript', () async {
      final pathA = _writeWav(3021, suffix: '第一条');
      final pathB = _writeWav(3022, frames: 60, suffix: '第二条');
      final pathC = _writeWav(3023, suffix: '第三条');
      final secondStarted = Completer<void>();
      final releaseSecond = Completer<void>();
      var call = 0;
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          call++;
          if (call == 1) return '第一条已完成';
          if (!secondStarted.isCompleted) secondStarted.complete();
          await releaseSecond.future;
          return '第二条不应落库';
        },
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _controller(asr);
      await c.loadAsrSettings();
      c.exportedPaths = [pathA, pathB, pathC];
      c.localPathsByFileId[3021] = pathA;
      c.localPathsByFileId[3022] = pathB;
      c.localPathsByFileId[3023] = pathC;

      final future = c.transcribeLocalExports([pathA, pathB, pathC]);
      await secondStarted.future;
      expect(c.batchTranscriptionActive, isTrue);
      expect(c.batchProgress?.index, 2);

      c.cancelBatchTranscription();
      expect(c.batchTranscriptionCancelRequested, isTrue);
      releaseSecond.complete();

      final outcome = await future;
      expect(outcome.cancelled, isTrue);
      expect(outcome.transcribed, 1);
      expect(outcome.failed, isEmpty);
      expect(outcome.remainingPaths, [pathB, pathC]);
      expect(c.batchTranscriptionActive, isFalse);
      expect(c.batchProgress, isNull);
      expect(c.transcriptForPath(pathA), '第一条已完成');
      expect(c.transcriptForPath(pathB), isNull);
      expect(c.transcriptForPath(pathC), isNull);
      final stored = await TranscriptStore.load();
      expect(stored.byPath[pathA], '第一条已完成');
    });

    test('per-item failures record reason and continue remaining items', () async {
      final pathOk1 = _writeWav(3031, suffix: '正常一');
      final pathEnc = p.join(_exports.path, '3032_加密.opus.bin');
      File(pathEnc).writeAsBytesSync(<int>[1, 2, 3, 4]);
      final pathMissing = p.join(_exports.path, '3033_已移除.wav');
      final pathBad = _writeWav(3034, suffix: '服务报错');
      final pathOk2 = _writeWav(3035, suffix: '正常二');

      var uploadCount = 0;
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          uploadCount++;
          if (uploadCount == 2) {
            throw const AsrTransportException(
              AsrTransportFailure.auth,
              'invalid key',
            );
          }
          return 'ok-$uploadCount';
        },
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _controller(asr);
      await c.loadAsrSettings();
      // pathMissing is deliberately omitted from exportedPaths.
      c.exportedPaths = [pathOk1, pathEnc, pathBad, pathOk2];

      final outcome = await c.transcribeLocalExports([
        pathOk1,
        pathEnc,
        pathMissing,
        pathBad,
        pathOk2,
      ]);

      expect(outcome.transcribed, 2);
      expect(outcome.skipped, 0);
      expect(outcome.cancelled, isFalse);
      expect(outcome.failed.map((f) => f.path), [
        pathEnc,
        pathMissing,
        pathBad,
      ]);
      expect(outcome.failed.every((f) => f.reason.isNotEmpty), isTrue);
      expect(outcome.remainingPaths, [pathEnc, pathMissing, pathBad]);
      expect(c.transcriptForPath(pathOk1), 'ok-1');
      expect(c.transcriptForPath(pathOk2), 'ok-3');
    });

    test('rejects concurrent batch or single transcription while busy', () async {
      final pathA = _writeWav(3041, suffix: 'A');
      final pathB = _writeWav(3042, suffix: 'B');
      final started = Completer<void>();
      final release = Completer<void>();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          if (!started.isCompleted) started.complete();
          await release.future;
          return '完成';
        },
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _controller(asr);
      await c.loadAsrSettings();
      c.exportedPaths = [pathA, pathB];

      final running = c.transcribeLocalExports([pathA]);
      await started.future;

      final secondBatch = await c.transcribeLocalExports([pathB]);
      expect(secondBatch.transcribed, 0);
      expect(secondBatch.failed, hasLength(1));
      expect(secondBatch.remainingPaths, [pathB]);

      final singleDuringBatch = await c.transcribeLocalExport(pathB);
      expect(singleDuringBatch.status, LocalTranscriptionStatus.failed);

      release.complete();
      final firstResult = await running;
      expect(firstResult.transcribed, 1);

      // Mutation-busy guard (active BLE download blocks batch transcription).
      c.downloadingFileId = 9999;
      final blockedByTransfer = await c.transcribeLocalExports([pathB]);
      expect(blockedByTransfer.transcribed, 0);
      expect(blockedByTransfer.failed, hasLength(1));
      expect(blockedByTransfer.remainingPaths, [pathB]);
    });
  });

  group('downloadAndTranscribeDeviceFile', () {
    test('uses local-copy shortcut without BLE download when complete copy exists', () async {
      const fileId = 4001;
      final localPath = _writeExactOpus(fileId, frames: 8);
      final wavPath = _writeWav(fileId, frames: 8);
      // Use the WAV as the registered local path (8 frames = 160 ms matches
      // sizeBytes: 160).
      File(localPath).deleteSync();
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => '本地直转完成',
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _DownloadTestableController(asrService: asr);
      addTearDown(c.dispose);
      await c.loadAsrSettings();
      final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
      c
        ..connected = false
        ..files = [entry]
        ..exportedPaths = [wavPath]
        ..localPathsByFileId[fileId] = wavPath;

      final outcome = await c.downloadAndTranscribeDeviceFile(entry);

      expect(c.downloadCalls, 0, reason: 'complete local copy skips BLE pull');
      expect(outcome.status, LocalTranscriptionStatus.done);
      expect(outcome.text, '本地直转完成');
      expect(c.transcriptForFileId(fileId), '本地直转完成');
    });

    test('downloads over BLE then transcribes when no local copy exists', () async {
      const fileId = 4002;
      final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => '下载后转写成功',
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _DownloadTestableController(asrService: asr)
        ..connected = true
        ..files = [entry]
        ..onDownloadFile = (file) => _writeWav(file.fileId, frames: 8);
      addTearDown(c.dispose);
      await c.loadAsrSettings();

      final outcome = await c.downloadAndTranscribeDeviceFile(entry);

      expect(c.downloadCalls, 1);
      expect(outcome.status, LocalTranscriptionStatus.done);
      expect(outcome.text, '下载后转写成功');
      expect(c.transcriptForFileId(fileId), '下载后转写成功');
    });

    test('fails cleanly when download does not produce a local copy', () async {
      const fileId = 4003;
      final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
      final asr = _legacyAsr(httpClient: RecordingHttpClient());
      final c = _DownloadTestableController(asrService: asr)
        ..connected = true
        ..files = [entry]
        ..onDownloadFile = (_) => null;
      addTearDown(c.dispose);
      await c.loadAsrSettings();

      final outcome = await c.downloadAndTranscribeDeviceFile(entry);

      expect(c.downloadCalls, 1);
      expect(outcome.status, LocalTranscriptionStatus.failed);
      expect(outcome.message, '下载失败：设备未响应');
    });

    test('Item 5b: fails cleanly when BLE link is disconnected even if controller flag is stale', () async {
      const fileId = 4004;
      final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
      final asr = _legacyAsr(httpClient: RecordingHttpClient());
      final ble = _NoopBle(connectedFlag: false);
      final c = _DownloadTestableController(asrService: asr, ble: ble)
        ..connected = true
        ..files = [entry]
        ..onDownloadFile = (file) => _writeWav(file.fileId, frames: 8);
      addTearDown(c.dispose);
      await c.loadAsrSettings();

      final outcome = await c.downloadAndTranscribeDeviceFile(entry);

      expect(c.downloadCalls, 0);
      expect(outcome.status, LocalTranscriptionStatus.failed);
    });

    test('Item 5c: early downloadFileOverBle return never transcribes an incomplete local opus', () async {
      const fileId = 4005;
      final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
      // Pre-seed an incomplete local file (only 1 frame instead of 8 frames).
      final incomplete = _writeExactOpus(fileId, frames: 1);
      var transcribeCalls = 0;
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          transcribeCalls++;
          return '不应转写残缺文件';
        },
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _DownloadTestableController(asrService: asr)
        ..connected = true
        ..files = [entry]
        ..exportedPaths = [incomplete]
        ..localPathsByFileId[fileId] = incomplete
        ..markPullResult = false
        ..onDownloadFile = (_) => incomplete;
      addTearDown(c.dispose);
      await c.loadAsrSettings();

      final outcome = await c.downloadAndTranscribeDeviceFile(entry);

      expect(c.downloadCalls, 1);
      expect(transcribeCalls, 0);
      expect(outcome.status, LocalTranscriptionStatus.failed);
      expect(c.transcriptForFileId(fileId), isNull);
    });

    test('Item 5a: downloadAndTranscribeDeviceFile and transcribeLocalExports yield active autoTransfer instead of failing busy', () async {
      const autoFileId = 4010;
      const targetFileId = 4011;
      final autoEntry = OfflineFileEntry(fileId: autoFileId, sizeBytes: 40);
      final targetEntry = OfflineFileEntry(fileId: targetFileId, sizeBytes: 40);
      final localWav = _writeWav(4012, frames: 2);
      final targetWav = _writeWav(targetFileId, frames: 2);
      File(targetWav).deleteSync();

      final autoPullStarted = Completer<void>();
      final fakePull = _HoldingBleFilePull(
        onPull: (file) async {
          if (file.fileId == autoFileId) {
            if (!autoPullStarted.isCompleted) autoPullStarted.complete();
            // Simulate a background auto-transfer that completes when cancelled.
            await Future<void>.delayed(const Duration(seconds: 5));
            throw StateError('auto transfer cancelled');
          }
          return _writeWav(file.fileId, frames: 2);
        },
      );
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => '让步后转写成功',
      );
      final asr = _legacyAsr(httpClient: http);
      final ble = _NoopBle(
        connectedFlag: true,
        listResponse: {autoFileId: 40, targetFileId: 40},
      );
      final c = RecorderController(
        ble: ble,
        blePull: fakePull,
        loadPersistedState: false,
        asrService: asr,
        fileListQuietWindow: const Duration(milliseconds: 20),
        persistedDeviceLoader: () async =>
            (bound: false, device: null, info: null),
        audioProfileSink: (_) async {},
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      );
      addTearDown(c.dispose);
      await c.loadAsrSettings();
      c
        ..connected = true
        ..encryptReady = true
        ..files = [autoEntry, targetEntry]
        ..exportedPaths = [localWav]
        ..localPathsByFileId[4012] = localWav;

      // Kick off real background auto-transfer and wait until active.
      c.autoRealtime = false;
      c.setAutoRealtime(true);
      await autoPullStarted.future.timeout(const Duration(seconds: 3));
      expect(c.autoTransferActive, isTrue);

      // 1) transcribeLocalExports yields active auto-transfer and succeeds.
      final batchOutcome = await c.transcribeLocalExports([localWav]);
      expect(batchOutcome.transcribed, 1);
      expect(batchOutcome.failed, isEmpty);
      expect(c.transcriptForPath(localWav), '让步后转写成功');

      // 2) Wait for background auto-transfer to re-arm, then test downloadAndTranscribeDeviceFile.
      final secondAutoStarted = Completer<void>();
      fakePull.onPull = (file) async {
        if (file.fileId == autoFileId) {
          if (!secondAutoStarted.isCompleted) secondAutoStarted.complete();
          await Future<void>.delayed(const Duration(seconds: 5));
          throw StateError('auto transfer cancelled');
        }
        return _writeWav(file.fileId, frames: 2);
      };
      await secondAutoStarted.future.timeout(const Duration(seconds: 3));
      expect(c.autoTransferActive, isTrue);

      final dlOutcome = await c.downloadAndTranscribeDeviceFile(targetEntry);
      expect(dlOutcome.status, LocalTranscriptionStatus.done);
      expect(dlOutcome.text, '让步后转写成功');
      expect(c.transcriptForFileId(targetFileId), '让步后转写成功');
    });
  });

  group('Item 2 & Item 15 batch/overwrite regressions', () {
    test('Item 2: failed re-transcription preserves existing good transcript and batch records failed + remainingPaths', () async {
      final pathA = _writeWav(4101, suffix: '保留好稿');
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async {
          throw const AsrTransportException(
            AsrTransportFailure.http,
            'HTTP 500',
          );
        },
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _controller(asr);
      await c.loadAsrSettings();
      c.exportedPaths = [pathA];
      c.localPathsByFileId[4101] = pathA;
      c.transcriptsByPath[pathA] = '原有完好文字稿';
      c.transcriptsByFileId[4101] = '原有完好文字稿';
      await c.persistTranscriptsForTesting();

      final single = await c.transcribeLocalExport(pathA);
      expect(single.status, LocalTranscriptionStatus.failed);
      expect(c.transcriptForPath(pathA), '原有完好文字稿');
      expect(c.transcriptForFileId(4101), '原有完好文字稿');

      final batch = await c.transcribeLocalExports(
        [pathA],
        overwriteExisting: true,
      );
      expect(batch.transcribed, 0);
      expect(batch.failed, hasLength(1));
      expect(batch.failed.single.path, pathA);
      expect(batch.remainingPaths, [pathA]);
      expect(c.transcriptForPath(pathA), '原有完好文字稿');
      final persisted = await TranscriptStore.load();
      expect(persisted.byPath[pathA], '原有完好文字稿');
    });

    test('Item 15: transcribeLocalExports separates doneUnpersisted into outcome.unpersisted and tracks partial notices', () async {
      final pathA = _writeWav(4201, suffix: '落盘失败');
      final http = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => '写盘失败但内存已有文本',
      );
      final asr = _legacyAsr(httpClient: http);
      final c = _controller(asr);
      await c.loadAsrSettings();
      c.exportedPaths = [pathA];
      c.localPathsByFileId[4201] = pathA;

      // Replace transcripts.json with a directory so TranscriptStore.save fails
      // and transcribeLocalExport returns LocalTranscriptionStatus.doneUnpersisted.
      if (File(_root.transcriptsFile.path).existsSync()) {
        File(_root.transcriptsFile.path).deleteSync();
      }
      Directory(_root.transcriptsFile.path).createSync(recursive: true);

      final outcome = await c.transcribeLocalExports([pathA]);
      expect(outcome.transcribed, 0);
      expect(outcome.unpersisted, 1);
      expect(outcome.failed, isEmpty);
      expect(outcome.remainingPaths, isEmpty);
      expect(c.transcriptForPath(pathA), '写盘失败但内存已有文本');
      Directory(_root.transcriptsFile.path).deleteSync(recursive: true);
    });
  });
}

class _HoldingBleFilePull extends BleFilePull {
  _HoldingBleFilePull({required this.onPull})
    : super(
        packets: const Stream.empty(),
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

  Future<String> Function(OfflineFileEntry file) onPull;
  Completer<String>? _active;

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    onTransportStart?.call();
    final c = Completer<String>();
    _active = c;
    onPull(file).then(
      (path) {
        if (!c.isCompleted) c.complete(path);
      },
      onError: (Object error, StackTrace st) {
        if (!c.isCompleted) c.completeError(error, st);
      },
    );
    try {
      return await c.future;
    } finally {
      if (identical(_active, c)) _active = null;
    }
  }

  @override
  void cancel() {
    final active = _active;
    if (active != null && !active.isCompleted) {
      active.completeError(StateError('BLE pull cancelled'));
    }
  }
}
