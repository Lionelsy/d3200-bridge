// The pending-export banner decides automatic hotspot joining from the
// structured `autoJoinStage`, never by inspecting the localized message. All
// stages render the auto-join busy layout in zh and en; a null stage renders
// the manual join prompt with credentials and an enabled Continue action.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

final _endpoint = WifiEndpoint(
  ssid: 'WiFi-test',
  password: '12345678',
  ip: '192.168.4.1',
  port: 4433,
);

class _BannerController extends RecorderController {
  _BannerController() : super(loadPersistedState: false) {
    connected = true;
  }

  int continuePendingCalls = 0;

  @override
  bool get hasPendingWifiExport => true;

  @override
  Future<void> continuePendingWifiExport() async {
    continuePendingCalls++;
    phase = AppPhase.busy;
    notifyListeners();
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> pumpBanner(
    WidgetTester tester,
    _BannerController controller, {
    required AppLocale locale,
  }) async {
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: locale,
      size: const Size(800, 1000),
      controller: controller,
    );
    await tester.pump();
  }

  bool actionEnabled(WidgetTester tester, String key) {
    final finder = find.byKey(ValueKey(key));
    expect(finder, findsOneWidget, reason: 'missing action $key');
    final widget = tester.widget(finder);
    if (widget is AccentButton) return widget.onPressed != null;
    if (widget is IconButton) return widget.onPressed != null;
    if (widget is ButtonStyleButton) return widget.onPressed != null;
    fail('unsupported action widget ${widget.runtimeType} for $key');
  }

  for (final (locale, l) in [(AppLocale.zh, zh), (AppLocale.en, en)]) {
    testWidgets(
      'every autoJoinStage renders the busy layout in ${locale.name}',
      (tester) async {
        final c = _BannerController();
        addTearDown(c.dispose);
        // Opposite-locale copy proves layout comes from the structured stage.
        final message = locale == AppLocale.zh
            ? en.libraryContinuingExport
            : zh.libraryContinuingExport;
        await pumpBanner(tester, c, locale: locale);
        expect(find.text(l.libraryPendingExportTitle), findsOneWidget);

        for (final stage in WifiAutoJoinStage.values) {
          c
            ..exportProgress = ExportProgress(
              phase: ExportPhase.awaitJoin,
              message: message,
              ssid: 'WiFi-test',
              password: '12345678',
              endpoint: _endpoint,
              autoJoinStage: stage,
            )
            ..notifyListeners();
          await tester.pump();

          expect(
            find.byKey(const ValueKey('files-pending-export-banner')),
            findsOneWidget,
            reason: '$stage',
          );
          expect(find.text(message), findsOneWidget, reason: '$stage');
          expect(
            actionEnabled(tester, 'files-pending-export-continue'),
            isFalse,
            reason: '$stage',
          );
          expect(
            actionEnabled(tester, 'files-pending-export-discard'),
            isTrue,
            reason: '$stage',
          );
          expect(
            find.byKey(const ValueKey('files-pending-export-cancel')),
            findsOneWidget,
            reason: '$stage',
          );
          expect(
            find.byKey(const ValueKey('files-pending-export-status')),
            findsNothing,
            reason: '$stage hides the manual credential block',
          );
          expect(
            find.text(l.libraryPendingSsidValue('WiFi-test')),
            findsNothing,
            reason: '$stage',
          );
          expect(
            find.text(l.libraryPendingPasswordValue('12345678')),
            findsNothing,
            reason: '$stage',
          );
          expect(actionEnabled(tester, 'files-pending-export-continue'), isFalse);
          expect(c.continuePendingCalls, 0);
        }

        // Without a stage the same phase is the manual join prompt.
        final manualMessage = locale == AppLocale.zh
            ? en.libraryPendingContinueFailed
            : zh.libraryPendingContinueFailed;
        c
          ..exportProgress = ExportProgress(
            phase: ExportPhase.awaitJoin,
            message: manualMessage,
            ssid: 'WiFi-test',
            password: '12345678',
            endpoint: _endpoint,
          )
          ..notifyListeners();
        await tester.pump();

        expect(
          find.byKey(const ValueKey('files-pending-export-status')),
          findsOneWidget,
        );
        expect(find.text(manualMessage), findsOneWidget);
        expect(find.text(l.libraryPendingSsidValue('WiFi-test')), findsOneWidget);
        expect(
          find.text(l.libraryPendingPasswordValue('12345678')),
          findsOneWidget,
        );
        expect(
          actionEnabled(tester, 'files-pending-export-continue'),
          isTrue,
        );
        expect(
          find.byKey(const ValueKey('files-pending-export-cancel')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'auto-join stages progress without dropping the busy layout in '
      '${locale.name}',
      (tester) async {
        final c = _BannerController();
        addTearDown(c.dispose);
        await pumpBanner(tester, c, locale: locale);

        for (final stage in WifiAutoJoinStage.values) {
          c
            ..exportProgress = ExportProgress(
              phase: ExportPhase.awaitJoin,
              message: 'stage:${stage.name}',
              ssid: 'WiFi-test',
              password: '12345678',
              endpoint: _endpoint,
              autoJoinStage: stage,
            )
            ..notifyListeners();
          await tester.pump();
          expect(find.text('stage:${stage.name}'), findsOneWidget);
          expect(
            actionEnabled(tester, 'files-pending-export-continue'),
            isFalse,
          );
          expect(
            find.byKey(const ValueKey('files-pending-export-cancel')),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
}
