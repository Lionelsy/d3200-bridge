// Locale projection for the menu-bar snapshot: every display string follows
// the active locale while the frozen 25-key JSON payload stays unchanged, and
// retranslate makes the presenter deliver the new-language snapshot.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/menu_bar_presenter.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/fake_ble_service_base.dart';

const _topLevelKeys = <String>[
  'connected',
  'bound',
  'scanning',
  'busy',
  'recording',
  'paused',
  'deviceName',
  'micBattery',
  'boxBattery',
  'micCharging',
  'boxCharging',
  'audioProfile',
  'stateLabel',
  'status',
  'error',
  'devices',
  'canStart',
  'canPause',
  'canResume',
  'canStop',
  'canDisconnect',
  'canBind',
  'canUnbind',
  'canScan',
  'canStopScan',
];

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

const _statusSeparators = <String>{'：', ':', '，', ',', '、', '·', ';', '；'};

bool _hasCjk(String? text) => text != null && _cjk.hasMatch(text);

/// The native popover strips a repeated state prefix only when the next
/// character is one of its separator set. Keep the English snapshot copy in
/// the same `"{state}: {detail}"` shape the popover expects.
void _expectAllowedStatusSeparator(String stateLabel, String? status) {
  expect(status, isNotNull);
  final base = stateLabel.endsWith('…')
      ? stateLabel.substring(0, stateLabel.length - 1)
      : stateLabel;
  expect(status, startsWith(base));
  final rest = status!.substring(base.length);
  expect(rest, isNotEmpty);
  expect(
    _statusSeparators,
    contains(rest[0]),
    reason: 'status "$status" must put an allowed separator after "$base"',
  );
}

class _FakeBle extends FakeBleServiceBase {
  _FakeBle() : super(connectedFlag: false);

  final List<List<int>> writes = <List<int>>[];

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
    if (!connectedFlag) throw StateError('未连接');
  }
}

class _ScenarioController extends RecorderController {
  _ScenarioController({
    this.paused = false,
    this.queued = false,
    this.takeUnknown = false,
    this.elapsed,
  }) : super(loadPersistedState: false);

  final bool paused;
  final bool queued;
  final bool takeUnknown;
  final Duration? elapsed;

  @override
  bool get recordingPaused => paused;

  @override
  bool get startQueued => queued;

  @override
  bool get deviceTakeMayBeOpen => takeUnknown;

  @override
  Duration? get activeTakeElapsed => elapsed;
}

RecorderController _controller({FakeBleServiceBase? ble}) {
  final controller = RecorderController(loadPersistedState: false, ble: ble);
  addTearDown(controller.dispose);
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('state labels and status project across menu states', () {
    final c = _controller();

    final offline = MenuBarSnapshot.fromController(c);
    expect(offline.stateLabel, zh.menuStateDisconnected);
    final offlineEn = MenuBarSnapshot.fromController(c, l10n: en);
    expect(offlineEn.stateLabel, en.menuStateDisconnected);
    expect(offlineEn.stateLabel, isNot(offline.stateLabel));
    expect(_hasCjk(offlineEn.stateLabel), isFalse);
    expect(offlineEn.status, isNull);
    expect(offlineEn.toJson().keys.toList(), _topLevelKeys);

    c.connected = true;
    final connected = MenuBarSnapshot.fromController(c, l10n: en);
    expect(connected.stateLabel, en.menuStateConnected);
    expect(connected.status, isNull);

    c.phase = AppPhase.connecting;
    final connecting = MenuBarSnapshot.fromController(c, l10n: en);
    expect(connecting.busy, isTrue);
    expect(connecting.stateLabel, en.menuStateConnecting);
    expect(connecting.status, isNull);

    c.phase = AppPhase.scanning;
    expect(
      MenuBarSnapshot.fromController(c, l10n: en).stateLabel,
      en.deviceScanning,
    );

    c.phase = AppPhase.busy;
    final saving = MenuBarSnapshot.fromController(c, l10n: en);
    expect(saving.stateLabel, en.snapshotBusySaving);
    expect(saving.status, isNull);

    c.phase = AppPhase.ready;
    c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
    final exporting = MenuBarSnapshot.fromController(c, l10n: en);
    expect(exporting.busy, isTrue);
    expect(exporting.stateLabel, en.wifiSheetTitleTransferring);
    expect(exporting.status, isNull);
    c.exportProgress = ExportProgress();

    c.recording = true;
    final recording = MenuBarSnapshot.fromController(c, l10n: en);
    expect(recording.stateLabel, en.statusRecording);
    expect(recording.status, en.snapshotStatusReceivingAudio);
    expect(_hasCjk(recording.stateLabel), isFalse);
    expect(_hasCjk(recording.status), isFalse);
    expect(recording.toJson().keys.toList(), _topLevelKeys);

    final recordingZh = MenuBarSnapshot.fromController(c, l10n: zh);
    expect(recordingZh.stateLabel, zh.statusRecording);
    expect(recordingZh.status, zh.snapshotStatusReceivingAudio);
    expect(recordingZh.toJson().keys.toList(), _topLevelKeys);
  });

  test('status templates cover paused, queued, elapsed and unknown take', () {
    final paused = _ScenarioController(paused: true)..connected = true;
    addTearDown(paused.dispose);
    final pausedEn = MenuBarSnapshot.fromController(paused, l10n: en);
    expect(pausedEn.paused, isTrue);
    expect(pausedEn.stateLabel, en.commonPaused);
    expect(pausedEn.status, en.snapshotStatusPausedKept);
    expect(_hasCjk(pausedEn.stateLabel), isFalse);
    expect(_hasCjk(pausedEn.status), isFalse);
    expect(pausedEn.status, startsWith(en.commonPaused));
    _expectAllowedStatusSeparator(en.commonPaused, pausedEn.status);
    expect(
      MenuBarSnapshot.fromController(paused, l10n: zh).status,
      zh.snapshotStatusPausedKept,
    );

    final queued = _ScenarioController(queued: true)..connected = true;
    addTearDown(queued.dispose);
    final queuedEn = MenuBarSnapshot.fromController(queued, l10n: en);
    expect(queuedEn.stateLabel, en.snapshotStateSavingPrevious);
    expect(queuedEn.status, en.homeQueuedStartPending);
    expect(_hasCjk(queuedEn.stateLabel), isFalse);
    expect(_hasCjk(queuedEn.status), isFalse);
    _expectAllowedStatusSeparator(
      en.snapshotStateSavingPrevious,
      queuedEn.status,
    );

    final unknown = _ScenarioController(takeUnknown: true);
    addTearDown(unknown.dispose);
    final unknownEn = MenuBarSnapshot.fromController(unknown, l10n: en);
    expect(unknownEn.stateLabel, en.menuStateTakeUnknown);
    expect(unknownEn.status, isNull);
    expect(_hasCjk(unknownEn.stateLabel), isFalse);

    final elapsed =
        _ScenarioController(elapsed: const Duration(minutes: 1, seconds: 2))
          ..connected = true
          ..recording = true;
    addTearDown(elapsed.dispose);
    final elapsedEn = MenuBarSnapshot.fromController(elapsed, l10n: en);
    expect(elapsedEn.stateLabel, en.statusRecording);
    expect(elapsedEn.status, en.snapshotStatusRecordedElapsed('01:02'));
    expect(_hasCjk(elapsedEn.status), isFalse);
    expect(
      MenuBarSnapshot.fromController(elapsed, l10n: zh).status,
      zh.snapshotStatusRecordedElapsed('01:02'),
    );
    expect(elapsedEn.toJson().keys.toList(), _topLevelKeys);
  });

  test('error row uses localized controller and bridge copy', () async {
    final ble = _FakeBle();
    final c = _controller(ble: ble);
    c.connected = true;
    await c.syncTime();
    expect(c.errorMessage, zh.menuStateDisconnected);
    expect(MenuBarSnapshot.fromController(c).error, zh.menuStateDisconnected);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    final controllerError = MenuBarSnapshot.fromController(c);
    expect(controllerError.stateLabel, en.menuStateConnected);
    expect(controllerError.error, en.menuStateDisconnected);
    expect(controllerError.error, isNot(zh.menuStateDisconnected));
    expect(controllerError.status, isNull);
    expect(_hasCjk(controllerError.stateLabel), isFalse);
    expect(_hasCjk(controllerError.error), isFalse);
    expect(controllerError.toJson().keys.toList(), _topLevelKeys);
    expect(ble.writes, isEmpty);

    final failed = _controller()
      ..connected = true
      ..updateBridgeHealth(
        nextBridgeHealth(
          const BridgeHealth.starting(),
          'device not found: soundcore Work',
        ),
      );
    final failedSnapshot = MenuBarSnapshot.fromController(failed);
    final driverReason = en.healthDetailDriverMissing('soundcore Work');
    expect(driverReason, endsWith('.'));
    expect(
      failedSnapshot.error,
      'Bridge error: Virtual sound card soundcore Work not found. '
      'Check the driver. Reinstall the driver and try again',
    );
    expect(
      failedSnapshot.error,
      en.snapshotBridgeErrorWithStep(
        driverReason.substring(0, driverReason.length - 1),
        en.healthNextStepReinstallDriver,
      ),
    );
    expect(failedSnapshot.error, isNot(contains('..')));
    expect(_hasCjk(failedSnapshot.error), isFalse);
    expect(failedSnapshot.toJson()['error'], failedSnapshot.error);
    expect(failedSnapshot.toJson().keys.toList(), _topLevelKeys);

    var partial = const BridgeHealth.starting();
    for (final line in const [
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work',
    ]) {
      partial = nextBridgeHealth(partial, line);
    }
    final partialController = _controller()
      ..connected = true
      ..updateBridgeHealth(partial);
    final partialSnapshot = MenuBarSnapshot.fromController(partialController);
    expect(
      partialSnapshot.error,
      en.snapshotBridgeNotReadyWithStep(
        en.healthReasonTcpNotReady,
        en.healthNextStepCheckPort,
      ),
    );
    expect(_hasCjk(partialSnapshot.error), isFalse);
    expect(partialSnapshot.toJson().keys.toList(), _topLevelKeys);
  });

  test(
    'explicit l10n argument overrides AppL10n.current for projected copy',
    () {
      final c = _controller()
        ..connected = true
        ..recording = true;
      expect(MenuBarSnapshot.fromController(c).stateLabel, zh.statusRecording);
      final zhSnapshot = MenuBarSnapshot.fromController(c, l10n: zh);
      expect(zhSnapshot.stateLabel, zh.statusRecording);
      expect(zhSnapshot.status, zh.snapshotStatusReceivingAudio);

      AppL10n.apply(const Locale('en'));
      expect(MenuBarSnapshot.fromController(c).stateLabel, en.statusRecording);
      final zhOverride = MenuBarSnapshot.fromController(c, l10n: zh);
      expect(zhOverride.stateLabel, zh.statusRecording);
      expect(zhOverride.status, zh.snapshotStatusReceivingAudio);
      expect(zhOverride.stateLabel, isNot(en.statusRecording));
    },
  );

  test('retranslate makes the presenter deliver an English snapshot', () async {
    final ble = _FakeBle();
    final c = _controller(ble: ble);
    c.connected = true;
    await c.syncTime();
    expect(c.errorMessage, zh.menuStateDisconnected);

    final pushes = <Map<String, Object?>>[];
    final presenter = MenuBarPresenter(
      source: c,
      snapshot: () => MenuBarSnapshot.fromController(c),
      sink: (json) async {
        pushes.add(json);
      },
      throttle: const Duration(milliseconds: 10),
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    expect(pushes, isNotEmpty);
    expect(pushes.last['stateLabel'], zh.menuStateConnected);
    expect(pushes.last['error'], zh.menuStateDisconnected);
    expect(pushes.last['status'], isNull);
    expect(pushes.last.keys.toList(), _topLevelKeys);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    await presenter.flush();
    expect(pushes.last['stateLabel'], en.menuStateConnected);
    expect(pushes.last['error'], en.menuStateDisconnected);
    expect(pushes.last['status'], isNull);
    expect(pushes.last['stateLabel'], isNot(zh.menuStateConnected));
    expect(pushes.last['error'], isNot(zh.menuStateDisconnected));
    expect(_hasCjk(pushes.last['error'] as String?), isFalse);
    expect(pushes.last.keys.toList(), _topLevelKeys);
    expect(
      ble.writes,
      isEmpty,
      reason: 'retranslate must not write to the device',
    );

    AppL10n.apply(const Locale('zh'));
    c.retranslate();
    await presenter.flush();
    expect(pushes.last['error'], zh.menuStateDisconnected);
    expect(pushes.last['stateLabel'], zh.menuStateConnected);
  });
}
