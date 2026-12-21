// Adversarial timing and failure cases for controller settings persistence.
//
// The controller must merge only its own eight fields into the newest stored
// snapshot, seed the default-input restore cache before the first save on
// load, and fail closed for automatic device deletion when the file is
// damaged. These tests race setters against the load/writeback queue and use
// the per-file app root so no real preferences are touched.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;
late File _settingsFile;

const AppSettings _seededPreferences = AppSettings(
  systemNotificationsEnabled: false,
  notifyRecordingDisconnected: false,
  notifyLowBattery: false,
  notifyBridgeUnhealthy: false,
  notifyTranscriptionDone: false,
  notifyInputGuardPaused: false,
  alertSoundEnabled: false,
  autoRestoreDefaultInput: true,
  monitorSleepWhenIdle: true,
  wifiJoinMode: WifiJoinMode.manual,
  listPaneWidth: 333.25,
  silentStart: false,
);

void _expectElevenKeys(AppSettings loaded) {
  expect(loaded.systemNotificationsEnabled, isFalse);
  expect(loaded.notifyRecordingDisconnected, isFalse);
  expect(loaded.notifyLowBattery, isFalse);
  expect(loaded.notifyBridgeUnhealthy, isFalse);
  expect(loaded.notifyTranscriptionDone, isFalse);
  expect(loaded.notifyInputGuardPaused, isFalse);
  expect(loaded.alertSoundEnabled, isFalse);
  expect(loaded.autoRestoreDefaultInput, isTrue);
  expect(loaded.monitorSleepWhenIdle, isTrue);
  expect(loaded.wifiJoinMode, WifiJoinMode.manual);
  expect(loaded.listPaneWidth, 333.25);
}

Future<void> _deleteSettingsArtifacts() async {
  for (final path in <String>[
    _settingsFile.path,
    '${_settingsFile.path}.tmp',
    '${_settingsFile.path}.legacy.bak',
    '${_settingsFile.path}.corrupt.bak',
  ]) {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

RecorderController _controller({
  required _FakeAudioInputService audio,
  _FakeWindowPreferencesService? window,
}) {
  final c = RecorderController(
    loadPersistedState: true,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioInputService: audio,
    windowPreferencesService: window ?? _FakeWindowPreferencesService(),
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_adv_');
    _settingsFile = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AudioInputService.debugResetInstanceState();
    await AppSettingsStore.debugDrainPendingWrites();
    AppSettingsStore.debugFileOverride = _settingsFile;
    await _settingsFile.parent.create(recursive: true);
    await _deleteSettingsArtifacts();
  });

  tearDown(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    AudioInputService.debugResetInstanceState();
  });

  test('concurrent preference setters keep every preference key and all '
      'three final values', () async {
    await AppSettingsStore.save(_seededPreferences, strict: true);
    final audio = _FakeAudioInputService();
    final c = _controller(audio: audio);
    await _until(() => c.settingsReady, reason: 'settings load');
    await AppSettingsStore.debugDrainPendingWrites();

    expect(audio.seedAutoRestoreCalls, 1);
    expect(audio.autoRestoreValue, isTrue);

    c.setAutoGenerateWav(true);
    final results = await Future.wait<SettingsApplyResult>([
      c.setSilentStart(true),
      c.setHideOnClose(false),
    ]);
    expect(results[0].ok, isTrue);
    expect(results[1].ok, isTrue);
    await AppSettingsStore.debugDrainPendingWrites();

    final loaded = await AppSettingsStore.load();
    expect(loaded.silentStart, isTrue);
    expect(loaded.hideOnClose, isFalse);
    expect(loaded.autoGenerateWav, isTrue);
    _expectElevenKeys(loaded);
    expect(audio.seedAutoRestoreCalls, 1,
        reason: 'later saves must not re-seed the global default-input cache');
  });

  test('immediate sync setters after the legacy pending writeback merge '
      'instead of resetting preference keys', () async {
    await AppSettingsStore.save(
      _seededPreferences.copyWith(pendingDeviceDeletes: const [424242]),
    );
    final audio = _FakeAudioInputService();
    final c = _controller(audio: audio);

    await _until(() => c.settingsReady, reason: 'settings load');
    // Fire both synchronous setters back-to-back while their queued updates
    // have not yet reached the serial store.
    c.setAutoDeleteDeviceRecordings(false);
    c.setAutoGenerateWav(true);
    await AppSettingsStore.debugDrainPendingWrites();

    final loaded = await AppSettingsStore.load();
    expect(loaded.pendingDeviceDeletes, isEmpty);
    expect(loaded.autoDeleteDeviceRecordings, isFalse);
    expect(loaded.autoGenerateWav, isTrue);
    _expectElevenKeys(loaded);
    expect(audio.seedAutoRestoreCalls, 1);
    expect(audio.autoRestoreValue, isTrue,
        reason: 'the persisted auto-restore choice must seed the cache');
    expect(loaded.autoDeleteNoticeSeen, isFalse);
  });

  test('persisted autoRestoreDefaultInput=false overrides a stale true cache',
      () async {
    await AppSettingsStore.save(
      _seededPreferences.copyWith(autoRestoreDefaultInput: false),
      strict: true,
    );
    final audio = _FakeAudioInputService()..autoRestoreValue = true;
    final c = _controller(audio: audio);
    await _until(() => c.settingsReady, reason: 'settings load');
    await AppSettingsStore.debugDrainPendingWrites();

    expect(audio.seedAutoRestoreCalls, 1);
    expect(audio.autoRestoreValue, isFalse);

    final loaded = await AppSettingsStore.load();
    expect(loaded.autoRestoreDefaultInput, isFalse);
    expect(loaded.monitorSleepWhenIdle, isTrue);
    expect(loaded.wifiJoinMode, WifiJoinMode.manual);
    expect(loaded.listPaneWidth, 333.25);
  });

  test('a corrupt settings file stays fail-closed after a controller save and '
      'preserves the damaged bytes', () async {
    const damaged =
        '{"autoDeleteDeviceRecordings":true,"silentStart":true,';
    await _settingsFile.writeAsString(damaged, flush: true);
    final audio = _FakeAudioInputService()..autoRestoreValue = true;
    final c = _controller(audio: audio);
    await _until(() => c.settingsReady, reason: 'settings load');

    expect(c.autoDeleteDeviceRecordings, isFalse);
    expect(c.silentStart, isFalse);
    expect(audio.seedAutoRestoreCalls, 1);

    c.setAutoDeleteDeviceRecordings(true);
    final result = await c.setSilentStart(true);
    expect(result.ok, isTrue);
    await AppSettingsStore.debugDrainPendingWrites();

    final backup = File('${_settingsFile.path}.corrupt.bak');
    expect(backup.existsSync(), isTrue);
    expect(await backup.readAsString(), damaged);

    final raw = await _settingsFile.readAsString();
    final json = jsonDecode(raw) as Map<String, dynamic>;
    expect(json['silentStart'], isTrue);
    expect(json['autoDeleteDeviceRecordings'], isTrue);
    expect((await AppSettingsStore.load()).autoDeleteDeviceRecordings, isTrue);
    // The damaged file had no preference keys; defaults must fill the rest.
    final loaded = await AppSettingsStore.load();
    expect(loaded.listPaneWidth, const AppSettings().listPaneWidth);
  });
}

class _FakeWindowPreferencesService implements WindowPreferencesService {
  final List<({bool silentStart, bool hideOnClose, bool initial})> calls = [];

  @override
  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  }) async {
    calls.add((
      silentStart: silentStart,
      hideOnClose: hideOnClose,
      initial: initial,
    ));
  }
}

class _FakeAudioInputService implements AudioInputService {
  AudioInputStatus refreshResult = const AudioInputStatus.unknown();
  bool autoRestoreValue = false;
  int seedAutoRestoreCalls = 0;

  @override
  void start(void Function(AudioInputStatus) onChange) {}

  @override
  void stop() {}

  @override
  Future<AudioInputStatus> refresh() async => refreshResult;

  @override
  Future<bool> setDefault() async => false;

  @override
  Future<bool> openSettings() async => true;

  @override
  bool get autoRestoreDefaultInput => autoRestoreValue;

  @override
  Future<bool> ensureAutoRestoreLoaded() async => autoRestoreValue;

  @override
  Future<void> setAutoRestoreDefaultInput(bool value) async {
    autoRestoreValue = value;
  }

  @override
  void seedAutoRestoreDefaultInput(bool value) {
    seedAutoRestoreCalls++;
    autoRestoreValue = value;
  }

  @override
  void dispose() {}
}
