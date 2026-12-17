import 'dart:async';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';

/// Minimal login-item adapter that never reaches the native channel.
class SilentLoginItemService implements LoginItemService {
  @override
  Future<LoginItemState> readStatus() async =>
      const LoginItemState(status: LoginItemStatus.notRegistered);

  @override
  Future<LoginItemState> setEnabled(bool enabled) async => readStatus();

  @override
  Future<bool> openSystemSettings() async => true;
}

/// Controller fake used by the settings-page widget tests.
///
/// Every async dependency the page reads is controllable through a gate so a
/// test can observe the in-flight state deterministically, and no call reaches
/// a platform channel, the real settings file or the BLE stack.
class SettingsControlsController extends RecorderController {
  SettingsControlsController({LoginItemService? loginItemService})
    : super(
        loadPersistedState: false,
        loginItemService: loginItemService ?? SilentLoginItemService(),
      );

  bool settingsReadyValue = true;

  @override
  bool get settingsReady => settingsReadyValue;

  bool autoRestoreValue = false;
  final List<bool> autoRestoreSets = <bool>[];
  Completer<void>? autoRestoreGate;

  @override
  bool get autoRestoreDefaultInput => autoRestoreValue;

  @override
  Future<void> setAutoRestoreDefaultInput(bool value) async {
    autoRestoreSets.add(value);
    final gate = autoRestoreGate;
    if (gate != null) await gate.future;
    autoRestoreValue = value;
    if (!_testDisposed) notifyListeners();
  }

  bool fixDefaultInputResult = true;
  Completer<void>? fixDefaultInputGate;
  int fixDefaultInputCalls = 0;

  @override
  Future<bool> fixDefaultInput() async {
    fixDefaultInputCalls++;
    final gate = fixDefaultInputGate;
    if (gate != null) await gate.future;
    return fixDefaultInputResult;
  }

  final Map<int, DeviceDeleteStatus?> deleteStatusById =
      <int, DeviceDeleteStatus?>{};
  final Map<int, DeviceDeleteRecheckResult> recheckResultById =
      <int, DeviceDeleteRecheckResult>{};
  final Map<int, Completer<void>> recheckGateById = <int, Completer<void>>{};
  final List<int> recheckCalls = <int>[];
  final Set<int> throwingRecheckIds = <int>{};

  @override
  DeviceDeleteStatus? deviceDeleteStatusForFileId(int? fileId) =>
      fileId == null ? null : deleteStatusById[fileId];

  @override
  Future<DeviceDeleteRecheckResult> recheckAndDeleteDeviceCopy(
    int fileId,
  ) async {
    recheckCalls.add(fileId);
    final gate = recheckGateById[fileId];
    if (gate != null) await gate.future;
    if (throwingRecheckIds.contains(fileId)) {
      throw StateError('recheck failed');
    }
    return recheckResultById[fileId] ??
        const DeviceDeleteRecheckResult.unavailable();
  }

  @override
  Future<AsrSettings> loadAsrSettings() async => const AsrSettings();

  @override
  Future<void> refreshLoginItemStatus() async {}

  bool _testDisposed = false;

  @override
  void dispose() {
    _testDisposed = true;
    super.dispose();
  }

  void debugNotify() => notifyListeners();
}

/// Audio-input adapter double for the controller passthrough contract.
///
/// It keeps its own value instead of the process-wide static cache, so a test
/// never depends on declaration order. The gate lets a test observe that the
/// controller waits for the service before notifying.
class RecordingAudioInputService implements AudioInputService {
  bool autoRestore = false;
  final List<bool> setAutoRestoreCalls = <bool>[];
  Completer<void>? setAutoRestoreGate;

  AudioInputStatus status = const AudioInputStatus.unknown();
  int setDefaultCalls = 0;
  bool setDefaultResult = true;
  int openSettingsCalls = 0;
  int refreshCalls = 0;
  bool disposed = false;
  void Function(AudioInputStatus)? _onChange;

  @override
  bool get autoRestoreDefaultInput => autoRestore;

  @override
  Future<void> setAutoRestoreDefaultInput(bool value) async {
    setAutoRestoreCalls.add(value);
    final gate = setAutoRestoreGate;
    if (gate != null) await gate.future;
    autoRestore = value;
  }

  @override
  void seedAutoRestoreDefaultInput(bool value) {
    autoRestore = value;
  }

  @override
  Future<bool> ensureAutoRestoreLoaded() async => autoRestore;

  @override
  void start(void Function(AudioInputStatus) onChange) {
    _onChange = onChange;
  }

  @override
  void stop() {
    _onChange = null;
  }

  @override
  Future<AudioInputStatus> refresh() async {
    refreshCalls++;
    return status;
  }

  @override
  Future<bool> setDefault() async {
    setDefaultCalls++;
    return setDefaultResult;
  }

  @override
  Future<bool> openSettings() async {
    openSettingsCalls++;
    return true;
  }

  @override
  void dispose() {
    disposed = true;
    _onChange = null;
  }

  void emitStatus(AudioInputStatus next) {
    status = next;
    _onChange?.call(next);
  }
}

/// Convenience status builder for the three default-input states.
AudioInputStatus audioInputStatus({
  bool supported = true,
  bool pluginInstalled = true,
  int? deviceId = 42,
  bool? isDefault,
  String? defaultInputName = 'MacBook Pro 麦克风',
}) => AudioInputStatus(
  supported: supported,
  pluginInstalled: pluginInstalled,
  deviceId: deviceId,
  isDefault: isDefault,
  defaultInputName: defaultInputName,
);

/// Device delete status builder.
DeviceDeleteStatus deleteStatus(
  DeviceDeleteStage stage,
  DeviceDeleteReason reason, {
  bool localCopyConfirmed = false,
}) => DeviceDeleteStatus(
  stage: stage,
  reason: reason,
  localCopyConfirmed: localCopyConfirmed,
);
