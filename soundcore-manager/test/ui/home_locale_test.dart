// Home (library) page locale coverage: header phases, record action, battery
// tooltips, take pills, queued/cancelled subtitles and notices in zh and en.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/home/auto_delete_notice.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

class _HomeLocaleController extends RecorderController {
  _HomeLocaleController() : super(loadPersistedState: false);

  bool queued = false;
  bool cancelNotice = false;
  DeviceInfoModel? fakeInfo;
  final Map<String, RecordingViewData> _views = {};
  RecordingReference? _current;

  @override
  bool get startQueued => queued;

  @override
  bool get startCancelNotice => cancelNotice;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) => fakeInfo;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  RecordingReference? get currentRecordingReference => _current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      _views[reference.key] ?? super.recordingView(reference);

  void showTake({
    bool live = false,
    bool paused = false,
    bool finalizing = false,
  }) {
    final reference = RecordingReference(sessionId: 'take-${_views.length}');
    _current = reference;
    recording = live;
    _views[reference.key] = RecordingViewData(
      reference: reference,
      title: 'current take',
      text: '',
      live: live,
      paused: paused,
      finalizing: finalizing,
      audioLocked: live || paused || finalizing,
    );
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> pumpHome(
    WidgetTester tester,
    _HomeLocaleController controller, {
    required AppLocale locale,
  }) {
    return pumpLocalized(
      tester,
      const HomeScreen(),
      locale: locale,
      size: const Size(800, 760),
      theme: AppTheme.light,
      controller: controller,
    );
  }

  testWidgets('home header phases follow zh and en', (tester) async {
    final c = _HomeLocaleController();
    addTearDown(c.dispose);
    final header = find.byKey(const ValueKey('workbench-header'));

    await pumpHome(tester, c, locale: AppLocale.zh);
    expect(find.text(zh.homeWorkbenchTitle), findsOneWidget);
    expect(find.descendant(of: header, matching: find.text(zh.commonNoDeviceConnected)), findsOneWidget);
    expect(find.text(zh.homeScanToFindDevice), findsOneWidget);
    expect(find.byKey(const ValueKey('workbench-scan')), findsOneWidget);
    expect(find.descendant(of: header, matching: find.text(zh.menuStartRecording)), findsOneWidget);

    await pumpHome(tester, c, locale: AppLocale.en);
    expect(find.text(en.homeWorkbenchTitle), findsOneWidget);
    expect(find.descendant(of: header, matching: find.text(en.commonNoDeviceConnected)), findsOneWidget);
    expect(find.text(en.homeScanToFindDevice), findsOneWidget);
    expect(find.descendant(of: header, matching: find.text(en.menuStartRecording)), findsOneWidget);
    expect(find.text(zh.homeWorkbenchTitle), findsNothing);
    expect(find.text(zh.homeScanToFindDevice), findsNothing);

    // Scanning and connecting phases localize.
    c
      ..phase = AppPhase.scanning
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.homeScanningNearby), findsOneWidget);

    c
      ..phase = AppPhase.connecting
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.menuStateConnecting), findsOneWidget);

    await pumpHome(tester, c, locale: AppLocale.zh);
    expect(find.text(zh.menuStateConnecting), findsOneWidget);

    c
      ..phase = AppPhase.scanning
      ..notifyListeners();
    await tester.pump();
    expect(find.text(zh.homeScanningNearby), findsOneWidget);

    // A remembered device shows as last connected, never as connected.
    c
      ..phase = AppPhase.idle
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        isD3200: true,
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.descendant(of: header, matching: find.text('soundcore Work')), findsOneWidget);
    expect(find.text(zh.commonLastConnected), findsOneWidget);

    await pumpHome(tester, c, locale: AppLocale.en);
    expect(find.descendant(of: header, matching: find.text('soundcore Work')), findsOneWidget);
    expect(find.text(en.commonLastConnected), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('connected header, battery tooltip and take pills follow locale',
      (tester) async {
    final c = _HomeLocaleController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..fakeInfo = DeviceInfoModel(battery: 80, charging: true, boxBattery: 40);
    addTearDown(c.dispose);
    final header = find.byKey(const ValueKey('workbench-header'));

    await pumpHome(tester, c, locale: AppLocale.zh);
    expect(find.descendant(of: header, matching: find.text('soundcore Work')), findsOneWidget);
    expect(find.text(zh.menuStateConnected), findsOneWidget);
    expect(find.descendant(of: header, matching: find.text(zh.menuStartRecording)), findsOneWidget);
    expect(find.byKey(const ValueKey('workbench-scan')), findsNothing);
    expect(find.text('80%'), findsOneWidget);
    expect(find.byTooltip(zh.menuMicBatteryTooltip('80%')), findsOneWidget);

    await pumpHome(tester, c, locale: AppLocale.en);
    expect(find.text(en.menuStateConnected), findsOneWidget);
    expect(find.descendant(of: header, matching: find.text(en.menuStartRecording)), findsOneWidget);
    expect(find.byTooltip(en.menuMicBatteryTooltip('80%')), findsOneWidget);
    expect(find.byTooltip(zh.menuMicBatteryTooltip('80%')), findsNothing);

    // Take pills replace the record control in every locale.
    c.showTake(paused: true);
    await tester.pump();
    final pill = find.byKey(const ValueKey('workbench-take-pill'));
    expect(find.descendant(of: pill, matching: find.text(en.commonPaused)), findsOneWidget);

    c.showTake(live: true);
    await tester.pump();
    expect(find.descendant(of: pill, matching: find.text(en.statusRecording)), findsOneWidget);

    c.showTake(finalizing: true);
    await tester.pump();
    expect(find.descendant(of: pill, matching: find.text(en.commonSaving)), findsOneWidget);

    await pumpHome(tester, c, locale: AppLocale.zh);
    expect(find.descendant(of: pill, matching: find.text(zh.commonSaving)), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('queued start and auto-start-cancelled subtitles follow locale',
      (tester) async {
    final c = _HomeLocaleController();
    addTearDown(c.dispose);

    c
      ..queued = true
      ..notifyListeners();
    await pumpHome(tester, c, locale: AppLocale.zh);
    expect(find.text(zh.homeQueuedStartPending), findsOneWidget);
    await pumpHome(tester, c, locale: AppLocale.en);
    expect(find.text(en.homeQueuedStartPending), findsOneWidget);
    expect(find.text(zh.homeQueuedStartPending), findsNothing);

    c
      ..queued = false
      ..cancelNotice = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.homeAutoStartCancelled), findsOneWidget);
    await pumpHome(tester, c, locale: AppLocale.zh);
    expect(find.text(zh.homeAutoStartCancelled), findsOneWidget);
    expect(find.text(en.homeAutoStartCancelled), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('home auto-delete notice renders current locale copy', (
    tester,
  ) async {
    final c = _HomeLocaleController();
    addTearDown(c.dispose);
    // Pin the static getters Home/Files use for the disclosure in both locales.
    expect(AutoDeleteNoticeBanner.titleFor(zh), zh.homeAutoDeleteNoticeTitle);
    expect(AutoDeleteNoticeBanner.summaryFor(en), en.homeAutoDeleteNoticeSummary);
    expect(AutoDeleteNoticeBanner.messageFor(en), en.homeAutoDeleteNoticeMessage);
    await pumpHome(tester, c, locale: AppLocale.en);
    expect(AutoDeleteNoticeBanner.title, en.homeAutoDeleteNoticeTitle);
  });
}
