// Localized rendering of the Home, Device and Library pages.
//
// English assertions read the generated catalog instead of hard-coding
// translations; Chinese expectations pin the existing copy byte-for-byte.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/home/auto_delete_notice.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> pumpHome(
    WidgetTester tester,
    RecorderController controller, {
    required AppLocale locale,
    Size size = const Size(800, 700),
  }) {
    return pumpLocalized(
      tester,
      const HomeScreen(),
      locale: locale,
      size: size,
      theme: AppTheme.light,
      controller: controller,
    );
  }

  testWidgets('home header and record action render the active locale', (
    tester,
  ) async {
    final c = _PagesLocaleController();
    addTearDown(c.dispose);

    await pumpHome(tester, c, locale: AppLocale.zh);
    final zhHeader = find.byKey(const ValueKey('workbench-header'));
    expect(find.text(zh.homeWorkbenchTitle), findsOneWidget);
    expect(
      find.descendant(
        of: zhHeader,
        matching: find.text(zh.commonNoDeviceConnected),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.homeScanToFindDevice), findsOneWidget);
    expect(
      find.descendant(
        of: zhHeader,
        matching: find.text(zh.menuStartRecording),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('workbench-scan')), findsOneWidget);
    expect(find.text(en.homeWorkbenchTitle), findsNothing);

    await pumpHome(tester, c, locale: AppLocale.en);
    final enHeader = find.byKey(const ValueKey('workbench-header'));
    expect(find.text(en.homeWorkbenchTitle), findsOneWidget);
    expect(
      find.descendant(
        of: enHeader,
        matching: find.text(en.commonNoDeviceConnected),
      ),
      findsOneWidget,
    );
    expect(find.text(en.homeScanToFindDevice), findsOneWidget);
    expect(
      find.descendant(
        of: enHeader,
        matching: find.text(en.menuStartRecording),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('workbench-scan')), findsOneWidget);
    expect(find.text(zh.homeWorkbenchTitle), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('home take pill and queued status follow the active locale', (
    tester,
  ) async {
    final c = _PagesLocaleController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      );
    addTearDown(c.dispose);

    c.showTake(paused: true);
    await pumpHome(tester, c, locale: AppLocale.zh);
    final pill = find.byKey(const ValueKey('workbench-take-pill'));
    expect(pill, findsOneWidget);
    expect(
      find.descendant(of: pill, matching: find.text(zh.commonPaused)),
      findsOneWidget,
    );

    await pumpHome(tester, c, locale: AppLocale.en);
    expect(pill, findsOneWidget);
    expect(
      find.descendant(of: pill, matching: find.text(en.commonPaused)),
      findsOneWidget,
    );
    expect(find.text(zh.commonPaused), findsNothing);

    c.showTake(live: true);
    await tester.pump();
    expect(
      find.descendant(of: pill, matching: find.text(en.statusRecording)),
      findsOneWidget,
    );
    expect(find.text(zh.statusRecording), findsNothing);

    await pumpHome(tester, c, locale: AppLocale.zh);
    expect(
      find.descendant(of: pill, matching: find.text(zh.statusRecording)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('home default-input guide renders zh and en', (tester) async {
    const inputName = 'MacBook Pro Microphone';
    final c = _PagesLocaleController()..connected = true;
    addTearDown(c.dispose);
    c.updateBridgeHealth(
      const BridgeHealth.ready(
        engineAxis: BridgeAxisState.up,
        tcpAxis: BridgeAxisState.up,
        readbackAxis: BridgeAxisState.up,
      ),
    );
    c.updateAudioInputStatus(
      const AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: false,
        defaultInputName: inputName,
      ),
    );

    await pumpHome(tester, c, locale: AppLocale.zh);
    final notice = find.byKey(
      const ValueKey('workbench-default-input-notice'),
    );
    expect(notice, findsOneWidget);
    expect(find.text(zh.homeDefaultInputNoticeTitle), findsOneWidget);
    expect(find.text(zh.homeDefaultInputHintCurrent(inputName)), findsOneWidget);
    expect(find.text(zh.menuSetDefaultInput), findsOneWidget);

    await tester.tap(find.text(zh.menuSetDefaultInput));
    await tester.pump();
    expect(c.fixDefaultInputCalls, 1);

    await pumpHome(tester, c, locale: AppLocale.en);
    expect(notice, findsOneWidget);
    expect(find.text(en.homeDefaultInputNoticeTitle), findsOneWidget);
    expect(find.text(en.homeDefaultInputHintCurrent(inputName)), findsOneWidget);
    expect(find.text(en.menuSetDefaultInput), findsOneWidget);
    expect(find.text(zh.homeDefaultInputNoticeTitle), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('home auto-delete disclosure renders zh and en', (tester) async {
    final c = _PagesLocaleController()..noticeVisible = true;
    addTearDown(c.dispose);

    await pumpHome(tester, c, locale: AppLocale.zh, size: const Size(800, 900));
    expect(find.byKey(const ValueKey('auto-delete-notice')), findsOneWidget);
    expect(find.text(zh.homeAutoDeleteNoticeTitle), findsOneWidget);
    expect(find.text(zh.homeAutoDeleteNoticeSummary), findsOneWidget);
    expect(AutoDeleteNoticeBanner.title, zh.homeAutoDeleteNoticeTitle);
    await tester.tap(find.text(zh.commonDetails));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<SelectableText>(
            find.byKey(const ValueKey('auto-delete-notice-details')),
          )
          .data,
      zh.homeAutoDeleteNoticeMessage,
    );
    await tester.tap(find.text(zh.commonClose));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('auto-delete-notice-details')),
      findsNothing,
    );

    await pumpHome(tester, c, locale: AppLocale.en, size: const Size(800, 900));
    expect(find.byKey(const ValueKey('auto-delete-notice')), findsOneWidget);
    expect(find.text(en.homeAutoDeleteNoticeTitle), findsOneWidget);
    expect(find.text(en.homeAutoDeleteNoticeSummary), findsOneWidget);
    expect(AutoDeleteNoticeBanner.title, en.homeAutoDeleteNoticeTitle);
    await tester.tap(find.text(en.commonDetails));
    await tester.pumpAndSettle();
    expect(find.text(en.homeAutoDeleteNoticeTitle), findsNWidgets(2));
    expect(
      tester
          .widget<SelectableText>(
            find.byKey(const ValueKey('auto-delete-notice-details')),
          )
          .data,
      en.homeAutoDeleteNoticeMessage,
    );
    await tester.tap(find.text(en.commonClose));
    await tester.pumpAndSettle();
    expect(find.text(zh.homeAutoDeleteNoticeTitle), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device page renders zh and en representative copy', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        productCode: 'D3200',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      );
    addTearDown(c.dispose);

    Future<void> pump({required AppLocale locale}) => pumpLocalized(
      tester,
      const DeviceScreen(),
      locale: locale,
      size: const Size(390, 1600),
      theme: AppTheme.light,
      controller: c,
    );

    await pump(locale: AppLocale.zh);
    expect(find.text(zh.navDevice), findsOneWidget);
    expect(find.text(zh.menuStateConnected), findsOneWidget);
    expect(find.text(zh.menuStartRecording), findsOneWidget);
    expect(find.widgetWithText(SectionLabel, zh.commonBattery), findsOneWidget);
    expect(find.text(zh.deviceMicLabel), findsOneWidget);
    expect(find.text(zh.deviceBoxLabel), findsOneWidget);

    await pump(locale: AppLocale.en);
    expect(find.text(en.navDevice), findsOneWidget);
    expect(find.text(en.menuStateConnected), findsOneWidget);
    expect(find.text(en.menuStartRecording), findsOneWidget);
    expect(find.widgetWithText(SectionLabel, en.commonBattery), findsOneWidget);
    expect(find.text(en.deviceMicLabel), findsOneWidget);
    expect(find.text(en.deviceBoxLabel), findsOneWidget);
    expect(find.text(zh.navDevice), findsNothing);
    expect(find.text(zh.deviceMicLabel), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('library empty state and transfer progress follow the locale', (
    tester,
  ) async {
    Future<void> pumpLibrary(
      RecorderController controller,
      AppLocale locale,
    ) async {
      await pumpLocalized(
        tester,
        const Scaffold(body: FilesBody()),
        locale: locale,
        size: const Size(800, 900),
        controller: controller,
      );
      await tester.pump();
    }

    final empty = RecorderController(loadPersistedState: false);
    addTearDown(empty.dispose);

    await pumpLibrary(empty, AppLocale.zh);
    expect(find.text(zh.libraryTabLocal), findsOneWidget);
    expect(find.text(zh.librarySearchLocalHint), findsOneWidget);
    expect(find.text(zh.libraryLocalEmptyTitle), findsOneWidget);
    expect(find.text(zh.libraryLocalEmptyBody), findsOneWidget);
    expect(find.text(zh.libraryViewDeviceTab), findsOneWidget);
    expect(find.text(zh.librarySortStatusNewest), findsOneWidget);

    await pumpLibrary(empty, AppLocale.en);
    expect(find.text(en.libraryTabLocal), findsOneWidget);
    expect(find.text(en.librarySearchLocalHint), findsOneWidget);
    expect(find.text(en.libraryLocalEmptyTitle), findsOneWidget);
    expect(find.text(en.libraryLocalEmptyBody), findsOneWidget);
    expect(find.text(en.libraryViewDeviceTab), findsOneWidget);
    expect(find.text(en.librarySortStatusNewest), findsOneWidget);
    expect(find.text(zh.libraryLocalEmptyTitle), findsNothing);
    expect(tester.takeException(), isNull);

    final progress = RecorderController(loadPersistedState: false);
    addTearDown(progress.dispose);
    progress
      ..exportProgress = ExportProgress(
        phase: ExportPhase.transferring,
        message: en.libraryContinuingExport,
        currentFileIndex: 1,
        totalFiles: 4,
        bytesReceived: 512,
        bytesExpected: 1024,
      )
      ..notifyListeners();

    await pumpLibrary(progress, AppLocale.zh);
    expect(
      find.text(zh.libraryFileProgressWithBytes(2, 4, '0.5', '1.0')),
      findsOneWidget,
    );
    expect(
      find.text(en.libraryFileProgressWithBytes(2, 4, '0.5', '1.0')),
      findsNothing,
    );

    await pumpLibrary(progress, AppLocale.en);
    expect(
      find.text(en.libraryFileProgressWithBytes(2, 4, '0.5', '1.0')),
      findsOneWidget,
    );
    expect(
      find.text(zh.libraryFileProgressWithBytes(2, 4, '0.5', '1.0')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });
}

class _PagesLocaleController extends RecorderController {
  _PagesLocaleController() : super(loadPersistedState: false);

  bool noticeVisible = false;
  int fixDefaultInputCalls = 0;
  final Map<String, RecordingViewData> _views = {};
  RecordingReference? _current;

  @override
  bool get shouldShowAutoDeleteNotice => noticeVisible;

  @override
  void acknowledgeAutoDeleteNotice() {
    noticeVisible = false;
    notifyListeners();
  }

  @override
  Future<bool> fixDefaultInput() async {
    fixDefaultInputCalls++;
    return false;
  }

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
