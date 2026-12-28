// A local transcription that cannot read its recording fails with a
// localized, path-free message on every client path.
//
// Clients without the bounded pipeline still read the recording through the
// legacy whole-file reader, which raises the raw I/O error. That text carries
// the absolute path of the recording; it must not reach the user-visible
// failure. A missing recording and a directory named like a recording are
// reported without the path, and a readable recording still transcribes.
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;

final _l = lookupAppLocalizations(const Locale('zh'));

const String _baseUrl = 'http://127.0.0.1:9';
const AsrSettings _settings = AsrSettings(
  baseUrl: _baseUrl,
  apiKeyRef: AsrSettings.apiKeyRefKeychain,
  chunkSeconds: 1,
  timeoutMs: 7000,
  model: 'test-model',
  language: 'zh',
);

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

/// Real [AsrService] without a profile or bounded runner, so the controller
/// takes the legacy whole-file path.
class _LegacyAsr extends AsrService {
  _LegacyAsr({
    super.settingsLoader,
    super.secretStore,
    super.httpClient,
  }) : super.forTesting(pcmPort: 0, logSink: _discardLog);

  static void _discardLog(String _) {}
}

String _writeWav(int fileId, {int frames = 2}) {
  final path = p.join(_root.exportsDir.path, '$fileId.wav');
  File(path).writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  return path;
}

Future<void> _until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for the condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_legacy_file_error_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    if (_root.exportsDir.existsSync()) {
      _root.exportsDir.deleteSync(recursive: true);
    }
    await _root.exportsDir.create(recursive: true);
    if (_root.transcriptsFile.existsSync()) _root.transcriptsFile.deleteSync();
  });

  Future<RecorderController> boot() async {
    final http = RecordingHttpClient(
      onTranscribe: (_, _, _, _, _) async => 'legacy text',
    );
    final asr = _LegacyAsr(
      settingsLoader: () async => _settings,
      secretStore: RecordingSecretStore(initial: 'sk-test'),
      httpClient: http,
    );
    addTearDown(asr.dispose);
    final controller = RecorderController(
      ble: _NoopBle(),
      loadPersistedState: false,
      asrService: asr,
      persistedDeviceLoader: () async => (bound: false, device: null, info: null),
      audioProfileSink: (_) async {},
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    );
    addTearDown(controller.dispose);
    await controller.loadAsrSettings();
    return controller;
  }

  test('a missing recording fails without its path in the message', () async {
    final controller = await boot();
    final path = p.join(_root.exportsDir.path, '2101.wav');

    final outcome = await controller.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, _l.errorRecordingFileMissing);
    expect(outcome.message, isNot(contains(_root.exportsDir.path)));
    expect(outcome.message, isNot(contains('2101.wav')));
    expect(controller.localTranscription.value, isNull);
  });

  test('a directory named like a recording fails without its path', () async {
    final controller = await boot();
    final path = p.join(_root.exportsDir.path, '2102.wav');
    await Directory(path).create();

    final outcome = await controller.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, _l.asrLocalFileUnreadable);
    expect(outcome.message, isNot(contains(_root.exportsDir.path)));
    expect(outcome.message, isNot(contains('2102.wav')));
  });

  test('an unreadable recording fails without its path', () async {
    final controller = await boot();
    final path = _writeWav(2103);
    final chmod = Process.runSync('chmod', <String>['000', path]);
    expect(chmod.exitCode, 0);
    addTearDown(() {
      Process.runSync('chmod', <String>['644', path]);
    });
    // The case only means something when the recording really cannot be read.
    expect(
      () => File(path).openSync(),
      throwsA(isA<FileSystemException>()),
      reason: 'precondition: the recording must be unreadable',
    );

    final outcome = await controller.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, _l.asrLocalFileUnreadable);
    expect(outcome.message, isNot(contains(_root.exportsDir.path)));
  });

  test('a readable recording still transcribes through the legacy path (control)', () async {
    final controller = await boot();
    final path = _writeWav(2104);

    final outcome = await controller.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'legacy text');
    await _until(() => controller.transcriptsByPath[path] == 'legacy text');
  });
}
