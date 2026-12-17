// Home visibility matrix for the macOS default-input notice.
//
// The app can detect that the system default input is not the virtual
// microphone, but inside the sandbox it cannot promise the one-shot switch
// works. These tests pin *when* Home speaks, what it says, and that the action
// is routed through `RecorderController` instead of a raw MethodChannel.
// `header_notice_layout_test.dart` covers the 45 % header budget.

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

const _noticeKey = ValueKey('workbench-default-input-notice');
const _bridgeNoticeKey = ValueKey('workbench-bridge-notice');

const AudioInputStatus _attention = AudioInputStatus(
  supported: true,
  pluginInstalled: true,
  deviceId: 42,
  isDefault: false,
  defaultInputName: 'MacBook Pro 麦克风',
);

/// Connected controller with a quiet library and a counted action override.
class _DefaultInputController extends RecorderController {
  _DefaultInputController({bool connected = true, bool recording = false})
    : super(loadPersistedState: false) {
    this.connected = connected;
    this.recording = recording;
    exportedPaths = [
      for (var i = 0; i < 20; i++) '/tmp/${1783917051 + i}_会议${i + 1}.wav',
    ];
  }

  int fixCalls = 0;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  bool get shouldShowAutoDeleteNotice => false;

  @override
  Future<bool> fixDefaultInput() async {
    fixCalls++;
    return false;
  }
}

void _readyAllAxes(_DefaultInputController c) {
  c.updateBridgeHealth(
    const BridgeHealth.ready(
      engineAxis: BridgeAxisState.up,
      tcpAxis: BridgeAxisState.up,
      readbackAxis: BridgeAxisState.up,
    ),
  );
}

Future<void> _pumpHome(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(800, 700),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: controller,
      child: MaterialApp(theme: AppTheme.light, home: const HomeScreen()),
    ),
  );
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('connected + end-to-end ready + attention shows one notice', (
    tester,
  ) async {
    final c = _DefaultInputController();
    addTearDown(c.dispose);
    _readyAllAxes(c);
    c.updateAudioInputStatus(_attention);

    await _pumpHome(tester, c);

    final notice = find.byKey(_noticeKey);
    expect(notice, findsOneWidget);
    final banner = tester.widget<InlineBanner>(notice);
    expect(banner.title, '系统默认输入不是 soundcore Work');
    expect(banner.detailsLabel, '设为默认输入');
    expect(banner.message, contains('MacBook Pro 麦克风'));
    expect(find.byKey(_bridgeNoticeKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a cold-start bridge stays silent on Home', (tester) async {
    final c = _DefaultInputController();
    addTearDown(c.dispose);
    c.updateAudioInputStatus(_attention);
    expect(c.bridgeHealth.state, BridgeState.starting);

    await _pumpHome(tester, c);

    expect(find.byKey(_noticeKey), findsNothing);
    expect(find.byKey(_bridgeNoticeKey), findsNothing);
  });

  testWidgets('a failed bridge keeps the input notice off Home', (tester) async {
    final c = _DefaultInputController();
    addTearDown(c.dispose);
    c.updateBridgeHealth(
      const BridgeHealth.failed(detail: '音频引擎启动失败，正在重试'),
    );
    c.updateAudioInputStatus(_attention);

    await _pumpHome(tester, c);

    expect(find.byKey(_bridgeNoticeKey), findsOneWidget);
    expect(find.byKey(_noticeKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('recording without a connection still speaks', (tester) async {
    final c = _DefaultInputController(connected: false, recording: true);
    addTearDown(c.dispose);
    _readyAllAxes(c);
    c.updateAudioInputStatus(_attention);

    await _pumpHome(tester, c);

    expect(find.byKey(_noticeKey), findsOneWidget);
  });

  testWidgets('an idempotent default input produces no notice', (tester) async {
    final c = _DefaultInputController();
    addTearDown(c.dispose);
    _readyAllAxes(c);
    c.updateAudioInputStatus(
      const AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: true,
      ),
    );

    await _pumpHome(tester, c);

    expect(find.byKey(_noticeKey), findsNothing);
  });

  testWidgets('an unavailable probe is fail-closed, not a warning', (
    tester,
  ) async {
    final c = _DefaultInputController();
    addTearDown(c.dispose);
    _readyAllAxes(c);
    expect(c.audioInput, const AudioInputStatus.unknown());

    await _pumpHome(tester, c);

    expect(find.byKey(_noticeKey), findsNothing);
  });

  testWidgets('the three-pane list pane carries the same notice', (
    tester,
  ) async {
    // Both `headerNotice` call sites must agree: a wide window mounts the
    // notice inside the list pane, not only in the single-column layout.
    final c = _DefaultInputController();
    addTearDown(c.dispose);
    _readyAllAxes(c);
    c.updateAudioInputStatus(_attention);

    await _pumpHome(tester, c, size: const Size(1000, 700));

    final listPane = find.byKey(const ValueKey('workbench-list-pane'));
    expect(listPane, findsOneWidget);
    expect(
      find.descendant(of: listPane, matching: find.byKey(_noticeKey)),
      findsOneWidget,
    );
  });

  testWidgets('the details action goes through the controller exactly once', (
    tester,
  ) async {
    final c = _DefaultInputController();
    addTearDown(c.dispose);
    _readyAllAxes(c);
    c.updateAudioInputStatus(_attention);

    await _pumpHome(tester, c);

    await tester.tap(find.text('设为默认输入'));
    await tester.pump();

    expect(c.fixCalls, 1);
  });
}
