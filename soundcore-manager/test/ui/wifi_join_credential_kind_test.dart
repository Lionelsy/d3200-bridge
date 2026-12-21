// Wi-Fi join sheet credential rows follow structured credential kinds.
//
// Copy tooltips, clipboard values and confirmations are chosen by row kind in
// both locales, and an absent endpoint hides only the endpoint row.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

class _CredentialKindController extends RecorderController {
  _CredentialKindController({this.includeEndpoint = true})
    : super(loadPersistedState: false) {
    connected = true;
    files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
  }

  final bool includeEndpoint;

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  int awaitCalls = 0;

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: '',
      ssid: endpoint.ssid,
      password: endpoint.password,
      endpoint: includeEndpoint ? endpoint : null,
    );
    notifyListeners();
    return endpoint;
  }

  @override
  Future<bool> isOnSoftApNetwork() async => false;

  @override
  Future<bool> awaitSoftApNetwork() async {
    awaitCalls++;
    return false;
  }

  @override
  Future<List<String>> continueWifiExport() async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  List<String> installClipboardMock(WidgetTester tester) {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    return copied;
  }

  Future<void> openSheet(
    WidgetTester tester,
    _CredentialKindController controller, {
    required AppLocale locale,
  }) async {
    final l = lookupAppLocalizations(Locale(locale.name));
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: locale,
      size: const Size(800, 1200),
      controller: controller,
    );
    await tester.pump();
    await tester.tap(find.text(l.libraryTabDeviceCount(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.libraryDownloadAllOverWifi));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  for (final (locale, l) in [(AppLocale.zh, zh), (AppLocale.en, en)]) {
    testWidgets(
      'credential copy follows the row kind in ${locale.name}',
      (tester) async {
        final c = _CredentialKindController();
        addTearDown(c.dispose);
        final copied = installClipboardMock(tester);
        await openSheet(tester, c, locale: locale);

        final sheet = find.byType(BottomSheet);
        expect(sheet, findsOneWidget);
        Finder inSheet(Finder matching) =>
            find.descendant(of: sheet, matching: matching);

        expect(inSheet(find.text('SSID')), findsOneWidget);
        expect(inSheet(find.text(l.wifiSheetPasswordLabel)), findsOneWidget);
        expect(inSheet(find.text(l.wifiSheetEndpointLabel)), findsOneWidget);
        expect(inSheet(find.text('WiFi-test')), findsOneWidget);
        expect(inSheet(find.text('12345678')), findsOneWidget);
        expect(inSheet(find.text('192.168.4.1:4433')), findsOneWidget);
        if (locale == AppLocale.en) {
          expect(inSheet(find.text('密码')), findsNothing);
          expect(inSheet(find.text('端点')), findsNothing);
        }

        await tester.tap(inSheet(find.byTooltip(l.wifiSheetCopySsidTooltip)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(copied.last, 'WiFi-test');
        expect(find.text(l.wifiSheetCopiedSsid), findsOneWidget);

        await tester.tap(
          inSheet(find.byTooltip(l.wifiSheetCopyPasswordTooltip)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(copied.last, '12345678');
        expect(find.text(l.wifiSheetCopiedPassword), findsOneWidget);

        await tester.tap(
          inSheet(find.byTooltip(l.wifiSheetCopyEndpointTooltip)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(copied.last, '192.168.4.1:4433');
        expect(find.text(l.wifiSheetCopiedEndpoint), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'missing endpoint hides only the endpoint row in ${locale.name}',
      (tester) async {
        final c = _CredentialKindController(includeEndpoint: false);
        addTearDown(c.dispose);
        final copied = installClipboardMock(tester);
        await openSheet(tester, c, locale: locale);

        final sheet = find.byType(BottomSheet);
        expect(sheet, findsOneWidget);
        Finder inSheet(Finder matching) =>
            find.descendant(of: sheet, matching: matching);

        expect(inSheet(find.text('SSID')), findsOneWidget);
        expect(inSheet(find.text(l.wifiSheetPasswordLabel)), findsOneWidget);
        expect(inSheet(find.text(l.wifiSheetEndpointLabel)), findsNothing);
        expect(
          inSheet(find.byTooltip(l.wifiSheetCopyEndpointTooltip)),
          findsNothing,
        );

        await tester.tap(inSheet(find.byTooltip(l.wifiSheetCopySsidTooltip)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(copied.last, 'WiFi-test');
        expect(find.text(l.wifiSheetCopiedSsid), findsOneWidget);

        await tester.tap(
          inSheet(find.byTooltip(l.wifiSheetCopyPasswordTooltip)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(copied.last, '12345678');
        expect(find.text(l.wifiSheetCopiedPassword), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
