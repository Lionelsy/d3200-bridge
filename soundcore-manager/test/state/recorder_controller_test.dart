import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  test('disconnected recorder cannot leave the live page active', () {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);

    controller
      ..connected = true
      ..recording = true;
    expect(controller.isLiveSession, isTrue);

    controller
      ..recording = false
      ..realtimeState = const RealtimeStreamState(active: true);
    expect(controller.isLiveSession, isTrue);

    controller
      ..connected = false
      ..recording = true;
    expect(controller.isLiveSession, isFalse);
  });

  test('a finished take converting to WAV does not block the next start', () {
    final controller = RecorderController(loadPersistedState: false)
      ..connected = true;
    addTearDown(controller.dispose);

    // The live transport is gone; only the local conversion remains.
    controller.debugSetRecordingFinalizing('file:702', true);

    // Starting a new take stays available (this is what used to wait 6–15 s
    // after a long recording), while destructive reset/delete keep the broad
    // finalize gate.
    expect(controller.blocksNewTake, isFalse);
    expect(controller.canStartRecording, isTrue);
    expect(controller.canResetDevice, isFalse);

    controller.debugSetRecordingFinalizing('file:702', false);
    expect(controller.canResetDevice, isTrue);
  });

  test('an active realtime tail queues a new start', () async {
    final controller = RecorderController(loadPersistedState: false)
      ..connected = true;
    addTearDown(controller.dispose);

    // The status frame was lost: no recording/paused flag, but the stream for
    // the previous take is still active. That is a finalizing take, not idle;
    // a press waits for it instead of failing.
    controller.handleRealtimeStateForTesting(
      const RealtimeStreamState(
        active: true,
        fileId: 701,
        path: '/tmp/701.wav',
        bytesReceived: 320,
      ),
    );
    expect(controller.recording, isFalse);
    expect(controller.recordingPaused, isFalse);
    expect(controller.blocksNewTake, isFalse);
    expect(controller.canStartRecording, isTrue);
    expect(controller.startQueued, isFalse);

    expect(await controller.startRecord(), isTrue);

    // Queued means delayed only: no take, no session state, no error.
    expect(controller.startQueued, isTrue);
    expect(controller.recording, isFalse);
    expect(controller.recordingPaused, isFalse);
    expect(controller.deviceTakeMayBeOpen, isFalse);
    // The only exit is the queue timeout or a disconnect, so the queue itself
    // must make the stop command available.
    expect(controller.canStopRecording, isTrue);
    expect(controller.statusMessage, contains('正在保存上一段'));
    expect(controller.errorMessage, isNull);

    // The stream's final inactive state clears the finalize marker and runs
    // the queued checked start. This controller has no live BLE link, so that
    // attempt fails closed instead of pretending to record.
    controller.handleRealtimeStateForTesting(
      const RealtimeStreamState(fileId: 701),
    );
    await pumpEventQueue();
    expect(controller.blocksNewTake, isFalse);
    expect(controller.startQueued, isFalse);
    expect(controller.recording, isFalse);
    expect(controller.canStopRecording, isFalse);
  });

  test('a live take stays pausable offline but cannot resume or stop', () {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);

    controller
      ..recording = true
      ..connected = false;
    expect(controller.canPauseRecording, isTrue);
    expect(controller.canResumeRecording, isFalse);
    expect(controller.canStopRecording, isFalse);
    expect(controller.canStartRecording, isFalse);

    controller.recording = false;
    expect(controller.canPauseRecording, isFalse);
  });

  testWidgets('Home displays recording history tabs while idle', (
    tester,
  ) async {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: const MaterialApp(home: HomeScreen()),
      ),
    );

    expect(find.text('本地'), findsOneWidget);
    expect(find.text('设备端'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('local-recordings-refresh')),
      findsOneWidget,
    );
  });

  testWidgets('settings only expose recording preferences', (tester) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );

    expect(find.text('设置'), findsNothing);
    expect(
      find.byKey(const ValueKey('settings-transfer-group')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-audio-profile-group')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-device-retention-group')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settings-stt-group')), findsNothing);
    expect(find.byKey(const ValueKey('apikey-soniox')), findsNothing);
    expect(find.byKey(const ValueKey('apikey-moss')), findsNothing);
    expect(
      find.byKey(const ValueKey('stt-display-mode-selector')),
      findsNothing,
    );
    expect(find.text('服务商'), findsNothing);
    expect(find.text('语音与翻译'), findsNothing);
    expect(find.text('实时模式'), findsNothing);

    final profileSelector = tester.widget<SegmentedButton<AudioProfile>>(
      find.descendant(
        of: find.byKey(const ValueKey('settings-audio-profile-group')),
        matching: find.byType(SegmentedButton<AudioProfile>),
      ),
    );
    profileSelector.onSelectionChanged?.call({AudioProfile.close});
    await tester.pump();
    expect(controller.audioProfile, AudioProfile.close);

    // 组内现在有两行开关，必须按行 key 取「用完删除设备录音」那一行。
    final retentionRow = find.byKey(
      const ValueKey('settings-auto-delete'),
    );
    expect(find.text('用完删除设备录音'), findsOneWidget);
    final retentionSwitch = tester.widget<Switch>(
      find.descendant(of: retentionRow, matching: find.byType(Switch)),
    );
    expect(retentionSwitch.value, isTrue);
    retentionSwitch.onChanged?.call(false);
    await tester.pump();
    expect(controller.autoDeleteDeviceRecordings, isFalse);
    expect(find.byType(SurfaceCard), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings expose four audio profiles including off', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );

    final profileSelector = tester.widget<SegmentedButton<AudioProfile>>(
      find.descendant(
        of: find.byKey(const ValueKey('settings-audio-profile-group')),
        matching: find.byType(SegmentedButton<AudioProfile>),
      ),
    );
    expect(
      profileSelector.segments.map((segment) => segment.value),
      [
        AudioProfile.far,
        AudioProfile.shirt,
        AudioProfile.close,
        AudioProfile.off,
      ],
    );
    expect(profileSelector.selected, {AudioProfile.shirt});
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-audio-profile-group')),
        matching: find.text('原声'),
      ),
      findsOneWidget,
    );

    profileSelector.onSelectionChanged?.call({AudioProfile.off});
    await tester.pump();

    expect(controller.audioProfile, AudioProfile.off);
    // The description line follows the new selection.
    expect(find.text(AudioProfile.off.description), findsOneWidget);
    // Four segments must still fit the 390-wide settings column.
    expect(tester.takeException(), isNull);
  });

  testWidgets('connected Device uses flat management sections', (tester) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = RecorderController(loadPersistedState: false)
      ..connected = true;
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: const MaterialApp(home: DeviceScreen()),
      ),
    );

    for (final key in [
      'device-battery-section',
      'device-recording-section',
      'device-pairing-section',
      'device-info-section',
      'device-danger-section',
    ]) {
      expect(find.byKey(ValueKey(key)), findsOneWidget);
    }
    expect(find.text('绑定后播报（实验）'), findsNothing);
    expect(find.byType(SurfaceCard), findsNothing);
    expect(find.byKey(const ValueKey('stop-recording-device')), findsOneWidget);
    expect(find.text('结束录音'), findsOneWidget);
  });

  testWidgets('Device page shows guard errors and blocks disconnect mid-take', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = RecorderController(loadPersistedState: false)
      ..connected = true
      ..recording = true
      ..errorMessage = '录音中不能绑定或解绑，请先结束录音';
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: const MaterialApp(home: DeviceScreen()),
      ),
    );

    // Controller guards must be visible here, not a silent no-op.
    expect(find.text('录音中不能绑定或解绑，请先结束录音'), findsOneWidget);

    // Disconnect must be routed through the guarded controller method and be
    // disabled while a take is open.
    expect(find.byTooltip('录音中不能断开连接'), findsOneWidget);
    final disconnectIcon = find.descendant(
      of: find.byType(AppBar),
      matching: find.byIcon(Icons.link_off_rounded),
    );
    expect(disconnectIcon, findsOneWidget);
    final disconnectButton = tester.widget<IconButton>(
      find.ancestor(of: disconnectIcon, matching: find.byType(IconButton)),
    );
    expect(
      disconnectButton.onPressed,
      isNull,
      reason: 'disconnect must be disabled while recording',
    );
  });
}
