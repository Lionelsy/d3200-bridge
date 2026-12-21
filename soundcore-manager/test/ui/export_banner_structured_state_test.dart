// Structured Wi-Fi export progress drives the pending-export banner state.
//
// Auto-join stages choose the banner layout by structured fields, not by the
// localized message text, so zh and en render the same state decisions.

import 'dart:async';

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

  bool pendingFlag = true;
  Completer<void>? continueGate;
  int continuePendingCalls = 0;

  @override
  bool get hasPendingWifiExport => pendingFlag;

  @override
  Future<void> continuePendingWifiExport() async {
    continuePendingCalls++;
    final gate = continueGate;
    if (gate != null) {
      await gate.future;
      return;
    }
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
      'auto-join stages use structured progress in ${locale.name}',
      (tester) async {
        final c = _BannerController();
        addTearDown(c.dispose);
        // Deliberately use the opposite locale's copy as the progress message:
        // the banner must not decide auto vs manual from the message language.
        final autoMessage = locale == AppLocale.zh
            ? en.libraryContinuingExport
            : zh.libraryContinuingExport;
        final manualMessage = locale == AppLocale.zh
            ? en.libraryPendingContinueFailed
            : zh.libraryPendingContinueFailed;

        await pumpBanner(tester, c, locale: locale);
        expect(find.text(l.libraryPendingExportTitle), findsOneWidget);

        for (final stage in WifiAutoJoinStage.values) {
          c
            ..exportProgress = ExportProgress(
              phase: ExportPhase.awaitJoin,
              message: autoMessage,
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
          expect(find.text(autoMessage), findsOneWidget, reason: '$stage');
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
            reason: '$stage',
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
        }

        // Same phase and credentials without a stage is the manual wait state:
        // continue is enabled and the credentials are spelled out.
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
      'verifyingIntegrity suppresses duplicate detail copy in ${locale.name}',
      (tester) async {
        final c = _BannerController();
        addTearDown(c.dispose);
        final gate = Completer<void>();
        c.continueGate = gate;
        final detail = locale == AppLocale.zh
            ? en.libraryVerifyingIntegrity
            : zh.libraryVerifyingIntegrity;

        await pumpBanner(tester, c, locale: locale);
        await tester.tap(
          find.byKey(const ValueKey('files-pending-export-continue')),
        );
        await tester.pump();
        expect(c.continuePendingCalls, 1);

        c
          ..exportProgress = ExportProgress(
            phase: ExportPhase.done,
            message: detail,
            verifyingIntegrity: true,
          )
          ..notifyListeners();
        await tester.pump();

        expect(
          find.byKey(const ValueKey('files-pending-export-verifying')),
          findsOneWidget,
        );
        expect(find.text(l.libraryVerifyingIntegrity), findsOneWidget);
        expect(find.text(detail), findsNothing);

        c
          ..exportProgress = ExportProgress(
            phase: ExportPhase.done,
            message: detail,
            verifyingIntegrity: false,
          )
          ..notifyListeners();
        await tester.pump();

        expect(
          find.byKey(const ValueKey('files-pending-export-verifying')),
          findsOneWidget,
        );
        expect(find.text(l.libraryVerifyingIntegrity), findsOneWidget);
        expect(find.text(detail), findsOneWidget);

        if (!gate.isCompleted) gate.complete();
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );
  }
}
