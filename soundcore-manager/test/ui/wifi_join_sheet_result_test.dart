// Wi-Fi export result sheet: staged result-first layout, collapsed
// diagnostics, one error surface while the sheet is open, and the verifying
// stage.
//
// `showModalBottomSheet` is a non-opaque route, so `FilesBody` and its
// `_ExportBanner` stay onstage behind the sheet. Every assertion on copy that
// the banner also renders is scoped to the `BottomSheet` (or to the sheet's
// own keyed row) and never asserted unscoped.

import 'dart:async';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

/// Wi-Fi sheet fake: [beginWifiExport] returns an endpoint, the network probe
/// always says "not joined" (manual start), [continueWifiExport] applies the
/// configured result (optionally after a raw-done hold and [gate], which is
/// the verifying stage), and [retryWifiHotspotCleanup] applies [retryStage].
class _ResultSheetController extends RecorderController {
  _ResultSheetController({this.gate}) : super(loadPersistedState: false) {
    connected = true;
    files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
  }

  final WifiEndpoint endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  /// When set, [continueWifiExport] waits for it before publishing the result.
  final Completer<void>? gate;

  int beginCalls = 0;
  int continueCalls = 0;
  int retryCleanupCalls = 0;
  bool restoreUnconfirmed = false;

  /// Raw-done snapshot published before waiting on [gate] (verifying stage).
  ExportProgress? verifyingHold;

  // Result applied by [continueWifiExport].
  bool resultVerified = true;
  List<String> resultSavedPaths = const [];
  List<WifiExportFileOutcome> resultOutcomes = const [];
  List<String> resultRejectedPaths = const [];
  ExportPhase resultPhase = ExportPhase.done;
  String resultMessage = '';
  String? resultError;
  WifiAutoJoinStage? resultStage;
  String? resultErrorText;

  /// Stage applied when the user taps retry-leave.
  WifiAutoJoinStage? retryStage;

  @override
  bool get wifiHotspotRestoreUnconfirmed => restoreUnconfirmed;

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    beginCalls++;
    exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: '请连接 Wi-Fi「${endpoint.ssid}」，然后点「继续导出」',
      ssid: endpoint.ssid,
      password: endpoint.password,
      endpoint: endpoint,
    );
    notifyListeners();
    return endpoint;
  }

  @override
  Future<bool> awaitSoftApNetwork() async => false;

  @override
  Future<void> retryWifiHotspotCleanup() async {
    retryCleanupCalls++;
    final next = retryStage;
    if (next != null) {
      exportProgress = exportProgress.copyWith(autoJoinStage: next);
    }
    notifyListeners();
  }

  @override
  Future<List<String>> continueWifiExport() async {
    continueCalls++;
    final hold = verifyingHold;
    if (hold != null) {
      wifiExportVerified = false;
      exportProgress = hold;
      notifyListeners();
    }
    final g = gate;
    if (g != null) await g.future;
    wifiExportVerified = resultVerified;
    wifiExportSavedPaths = resultSavedPaths;
    wifiExportFileOutcomes = resultOutcomes;
    wifiExportRejectedPaths = resultRejectedPaths;
    exportProgress = exportProgress.copyWith(
      phase: resultPhase,
      message: resultMessage,
      savedPaths: resultSavedPaths,
      error: resultError,
      clearError: resultError == null,
      autoJoinStage: resultStage,
      clearAutoJoinStage: resultStage == null,
      verifyingIntegrity: false,
    );
    final errorText = resultErrorText;
    if (errorText != null) errorMessage = errorText;
    notifyListeners();
    return resultSavedPaths;
  }
}

bool _rectInside(Rect inner, Rect outer) {
  const eps = 0.01;
  return inner.left >= outer.left - eps &&
      inner.top >= outer.top - eps &&
      inner.right <= outer.right + eps &&
      inner.bottom <= outer.bottom + eps;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Finder inSheet(Finder matching) =>
      find.descendant(of: find.byType(BottomSheet), matching: matching);

  /// Opens the Wi-Fi join sheet from the device tab and taps the primary
  /// action so `continueWifiExport()` runs. The pre-result stage keeps its
  /// scrollable column, so the primary is scrolled into view before tapping
  /// (at large text scales it sits below the fold).
  Future<void> openSheet(
    WidgetTester tester,
    _ResultSheetController c, {
    AppLocale locale = AppLocale.zh,
    Size size = const Size(800, 900),
    double textScale = 1.0,
    ThemeData? theme,
  }) async {
    final l = lookupAppLocalizations(Locale(locale.name));
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: locale,
      size: size,
      textScale: textScale,
      theme: theme ?? AppTheme.light,
      controller: c,
    );
    await tester.pump();
    await tester.tap(find.text(l.libraryTabDeviceCount(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.libraryDownloadAllOverWifi));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(
      find.byKey(const ValueKey('wifi-export-primary')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('wifi-export-primary')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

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

  List<WifiExportFileOutcome> integrityOutcomes(int count) => [
    for (var i = 0; i < count; i++)
      WifiExportFileOutcome(
        fileName: 'rec$i.opus',
        status: WifiExportFileStatus.integrityFailed,
      ),
  ];

  testWidgets(
    'mixed failed result shows the neutral not-confirmed conclusion first '
    'with no manual-hotspot content or failure SnackBar',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const []
        ..resultOutcomes = const [
          WifiExportFileOutcome(
            fileName: 'a.opus',
            status: WifiExportFileStatus.integrityFailed,
          ),
          WifiExportFileOutcome(
            fileName: 'b.opus',
            status: WifiExportFileStatus.ownershipUnconfirmed,
          ),
        ]
        ..resultRejectedPaths = const ['a.opus', 'b.opus']
        ..resultPhase = ExportPhase.error
        ..resultMessage = l.statusExportDoneNoFiles
        ..resultError = l.errorExportOwnershipUnconfirmed
        ..resultErrorText = l.errorExportOwnershipUnconfirmed;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(find.byKey(const ValueKey('wifi-result-header')), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-result-title')), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('wifi-export-view-local')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wifi-result-details-toggle')),
        findsOneWidget,
      );
      expect(inSheet(find.text(l.wifiResultTitleNotConfirmed)), findsOneWidget);
      expect(inSheet(find.text(l.wifiResultSummaryMixed(2))), findsOneWidget);
      expect(find.text(l.wifiResultSummaryNotConfirmed(2)), findsNothing);
      expect(find.text(l.wifiResultReasonIntegrityFailed(1)), findsOneWidget);
      expect(
        find.text(l.wifiResultReasonOwnershipUnconfirmed(1)),
        findsOneWidget,
      );
      expect(find.text(l.wifiResultNextStepCheckLibrary), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-retry')), findsNothing);
      expect(
        find.byKey(const ValueKey('wifi-result-details-list')),
        findsNothing,
      );
      expect(find.text('a.opus'), findsNothing);
      expect(find.byKey(const ValueKey('wifi-export-cancel')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-export-primary')), findsNothing);
      expect(
        find.byKey(const ValueKey('wifi-join-oneclick-notice')),
        findsNothing,
      );
      expect(find.text(l.wifiSheetHotspotInfoCard('WiFi-test')), findsNothing);
      expect(find.text('WiFi-test'), findsNothing);
      expect(find.text('12345678'), findsNothing);
      expect(find.text(l.wifiSheetOpenWifiSettings), findsNothing);
      expect(find.text(l.wifiSheetCopyCredentials), findsNothing);
      expect(find.byTooltip(l.wifiSheetCopySsidTooltip), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'expanded details list one row per file with normal-name and status '
    'colours and copy diagnostics builds the full block',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const ['/tmp/w.opus']
        ..resultOutcomes = const [
          WifiExportFileOutcome(
            fileName: 'i.opus',
            status: WifiExportFileStatus.integrityFailed,
          ),
          WifiExportFileOutcome(
            fileName: 'w.opus',
            status: WifiExportFileStatus.wavConversionFailed,
          ),
          WifiExportFileOutcome(
            fileName: 'o.opus',
            status: WifiExportFileStatus.ownershipUnconfirmed,
          ),
          WifiExportFileOutcome(
            fileName: 'm.opus',
            status: WifiExportFileStatus.missingOrUnusable,
          ),
        ]
        ..resultRejectedPaths = const ['i.opus', 'w.opus', 'o.opus', 'm.opus']
        ..resultPhase = ExportPhase.done
        ..resultMessage = l.statusExportedFiles(1)
        ..resultStage = WifiAutoJoinStage.restored;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      final copied = installClipboardMock(tester);
      final toggle = find.byKey(const ValueKey('wifi-result-details-toggle'));
      expect(toggle, findsOneWidget);
      await tester.tap(toggle);
      await tester.pump();

      expect(
        find.byKey(const ValueKey('wifi-result-details-list')),
        findsOneWidget,
      );
      for (var i = 0; i < 4; i++) {
        expect(
          find.byKey(ValueKey('wifi-result-details-row-$i')),
          findsOneWidget,
          reason: 'details row $i',
        );
      }
      final fileName = tester.widget<Text>(find.text('i.opus'));
      expect(fileName.style?.color, AppThemeColors.light.textPrimary);

      // Diagnostic labels are small text on the sheet. Use the darker
      // error ink on linen, keeping the signal red for the status icon.
      for (final (label, color) in [
        (l.wifiResultStatusIntegrityFailed, AppThemeColors.light.dangerText),
        (l.wifiResultStatusWavConversionFailed, AppThemeColors.light.warning),
        (l.wifiResultStatusOwnershipUnconfirmed, AppThemeColors.light.warning),
        (l.wifiResultStatusMissingOrUnusable, AppThemeColors.light.dangerText),
      ]) {
        final status = tester.widget<Text>(find.text(label));
        expect(status.style?.color, color, reason: '$label colour');
      }

      final copy = find.byKey(const ValueKey('wifi-result-copy-diagnostics'));
      expect(copy, findsOneWidget);
      await tester.tap(copy);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(copied, [
        [
          l.wifiResultTitlePartial,
          l.wifiResultSummaryPartial(1, 3),
          l.wifiResultReasonIntegrityFailed(1),
          l.wifiResultReasonWavConversionFailed(1),
          l.wifiResultReasonOwnershipUnconfirmed(1),
          l.wifiResultReasonMissingOrUnusable(1),
          l.wifiResultNextStepCheckLibrary,
          l.wifiSheetNetworkRestored,
          'i.opus: ${l.wifiResultStatusIntegrityFailed}',
          'w.opus: ${l.wifiResultStatusWavConversionFailed}',
          'o.opus: ${l.wifiResultStatusOwnershipUnconfirmed}',
          'm.opus: ${l.wifiResultStatusMissingOrUnusable}',
        ].join('\n'),
      ]);
      expect(find.text(l.wifiResultDiagnosticsCopied), findsOneWidget);
    },
  );

  testWidgets('attention result keeps diagnostics collapsed and scrollable and '
      'retry-leave restores the network row', (tester) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final outcomes = integrityOutcomes(29);
    final names = [for (final o in outcomes) o.fileName];
    final c = _ResultSheetController()
      ..resultVerified = true
      ..resultSavedPaths = const ['/tmp/w.opus']
      ..resultOutcomes = outcomes
      ..resultRejectedPaths = names
      ..resultPhase = ExportPhase.done
      ..resultMessage = l.statusExportedFiles(1)
      ..resultStage = WifiAutoJoinStage.attention
      ..retryStage = WifiAutoJoinStage.restored;
    addTearDown(c.dispose);
    await openSheet(tester, c);

    expect(inSheet(find.text(l.wifiResultTitlePartial)), findsOneWidget);
    expect(find.text(l.wifiResultSummaryPartial(1, 29)), findsOneWidget);

    final toggle = find.byKey(const ValueKey('wifi-result-details-toggle'));
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pump();

    final list = find.byKey(const ValueKey('wifi-result-details-list'));
    expect(list, findsOneWidget);
    expect(
      tester.getSize(list).height,
      lessThanOrEqualTo(AppLayout.resultScrollMaxHeight),
    );

    final networkRow = find.byKey(const ValueKey('wifi-join-network-status'));
    expect(networkRow, findsOneWidget);
    final networkText = find.descendant(
      of: networkRow,
      matching: find.text(l.wifiSheetNetworkAttention),
    );
    expect(networkText, findsOneWidget);
    expect(
      tester.widget<Text>(networkText).style?.color,
      AppThemeColors.light.warning,
    );

    expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-join-retry-leave')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('wifi-export-view-local')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('wifi-export-retry')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('wifi-join-retry-leave')));
    await tester.pump();
    expect(c.retryCleanupCalls, 1);
    expect(inSheet(find.text(l.wifiSheetNetworkRestored)), findsOneWidget);
    expect(
      find.byKey(const ValueKey('files-export-network-status')),
      findsOneWidget,
    );
    expect(find.text(l.wifiSheetNetworkRestored), findsNWidgets(2));
    expect(find.byKey(const ValueKey('wifi-join-retry-leave')), findsNothing);
    expect(find.byKey(const ValueKey('wifi-export-retry')), findsOneWidget);

    // Variant: the leave succeeded but the previous network is unconfirmed.
    // Drop the open sheet first so its modal route cannot survive the next
    // `pumpLocalized` (the MaterialApp element is reused across pumps).
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(find.byType(BottomSheet), findsNothing);

    final c2 = _ResultSheetController()
      ..restoreUnconfirmed = true
      ..resultVerified = true
      ..resultSavedPaths = const ['/tmp/w.opus']
      ..resultOutcomes = outcomes
      ..resultRejectedPaths = names
      ..resultPhase = ExportPhase.done
      ..resultMessage = l.statusExportedFiles(1)
      ..resultStage = WifiAutoJoinStage.attention;
    addTearDown(c2.dispose);
    await openSheet(tester, c2);
    expect(
      inSheet(find.text(l.wifiSheetNetworkAttentionRestore)),
      findsOneWidget,
    );
  });

  testWidgets(
    'all-saved result shows the saved title with the separated network row '
    'and view-local closes to the library tab',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const ['/tmp/1700000000.wav']
        ..resultOutcomes = const []
        ..resultRejectedPaths = const []
        ..resultPhase = ExportPhase.done
        ..resultMessage = l.statusExportedFiles(1)
        ..resultStage = WifiAutoJoinStage.restored;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(find.text(l.wifiResultTitleSaved), findsOneWidget);
      expect(find.text(l.wifiResultSummarySaved(1)), findsOneWidget);

      final networkRow = find.byKey(const ValueKey('wifi-join-network-status'));
      expect(networkRow, findsOneWidget);
      expect(
        find.descendant(
          of: networkRow,
          matching: find.text(l.wifiSheetNetworkRestored),
        ),
        findsOneWidget,
      );

      expect(find.byKey(const ValueKey('wifi-export-error')), findsNothing);
      expect(
        find.byKey(const ValueKey('wifi-result-details-toggle')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('wifi-export-view-local')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('wifi-export-retry')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-join-retry-leave')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('wifi-export-view-local')));
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsNothing);
      expect(
        find.byKey(const ValueKey('local-recording-search')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('device-recording-search')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('files-export-banner')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('files-export-saved-paths')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'all-saved result without a network stage closes the sheet and shows '
    'the saved-count SnackBar',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const ['/tmp/1700000000.wav']
        ..resultOutcomes = const []
        ..resultRejectedPaths = const []
        ..resultPhase = ExportPhase.done
        ..resultMessage = l.statusExportedFiles(1);
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text(l.wifiSheetSavedCount(1)), findsOneWidget);
      expect(
        find.byKey(const ValueKey('files-export-saved-paths')),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsOneWidget);
    },
  );

  testWidgets(
    'verifying stage shows the checking title and row until the result arrives',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final gate = Completer<void>();
      final c = _ResultSheetController(gate: gate)
        ..verifyingHold = const ExportProgress(
          phase: ExportPhase.done,
          message: '导出完成但没有完整文件',
        )
        ..resultVerified = true
        ..resultSavedPaths = const ['/tmp/w.opus']
        ..resultOutcomes = const [
          WifiExportFileOutcome(
            fileName: 'i.opus',
            status: WifiExportFileStatus.integrityFailed,
          ),
          WifiExportFileOutcome(
            fileName: 'w.opus',
            status: WifiExportFileStatus.wavConversionFailed,
          ),
          WifiExportFileOutcome(
            fileName: 'o.opus',
            status: WifiExportFileStatus.ownershipUnconfirmed,
          ),
          WifiExportFileOutcome(
            fileName: 'm.opus',
            status: WifiExportFileStatus.missingOrUnusable,
          ),
        ]
        ..resultRejectedPaths = const ['i.opus', 'w.opus', 'o.opus', 'm.opus']
        ..resultPhase = ExportPhase.done
        ..resultMessage = l.statusExportedFiles(1)
        ..resultStage = WifiAutoJoinStage.restored;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(find.text(l.wifiSheetTitleVerifying), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-join-verifying')), findsOneWidget);
      expect(find.text(l.wifiSheetVerifyingDetail), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-close')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-export-cancel')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-result-title')), findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byKey(const ValueKey('wifi-result-title')), findsOneWidget);
      expect(inSheet(find.text(l.wifiResultTitlePartial)), findsOneWidget);
    },
  );

  testWidgets(
    'missing-or-unusable failure collapses details, hides integrity wording '
    'and closes to clear the export state',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const []
        ..resultOutcomes = const [
          WifiExportFileOutcome(
            fileName: '1700000000.opus.bin',
            status: WifiExportFileStatus.missingOrUnusable,
          ),
        ]
        ..resultRejectedPaths = const ['1700000000.opus.bin']
        ..resultPhase = ExportPhase.error
        ..resultMessage = l.statusExportDoneNoFiles
        ..resultError = l.errorExportMissingOrUnusable
        ..resultErrorText = l.errorExportMissingOrUnusable;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(inSheet(find.text(l.libraryExportIncomplete)), findsOneWidget);
      expect(find.text(l.wifiResultSummaryNoneSaved), findsOneWidget);
      expect(find.text(l.wifiResultReasonMissingOrUnusable(1)), findsOneWidget);
      expect(find.text(l.wifiResultNextStepRetry), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-retry')), findsOneWidget);
      expect(find.text(l.wifiResultDetailsToggle(1)), findsOneWidget);
      expect(find.textContaining('未通过完整性校验：'), findsNothing);
      expect(find.text('1700000000.opus.bin'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey('wifi-result-details-toggle')),
      );
      await tester.pump();
      expect(find.text('1700000000.opus.bin'), findsOneWidget);
      expect(find.text(l.wifiResultStatusMissingOrUnusable), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('wifi-export-close')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(BottomSheet), findsNothing);
      expect(c.exportProgress.phase, ExportPhase.idle);
      expect(c.wifiExportSavedPaths, isEmpty);
      expect(c.wifiExportFileOutcomes, isEmpty);
      expect(c.errorMessage, l.errorExportMissingOrUnusable);
      expect(find.byKey(const ValueKey('files-error-banner')), findsOneWidget);
      expect(find.byKey(const ValueKey('files-export-banner')), findsNothing);
    },
  );

  testWidgets(
    'retry-export from a missing-or-unusable failure restarts the session '
    'at the manual join stage',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const []
        ..resultOutcomes = const [
          WifiExportFileOutcome(
            fileName: '1700000000.opus.bin',
            status: WifiExportFileStatus.missingOrUnusable,
          ),
        ]
        ..resultRejectedPaths = const ['1700000000.opus.bin']
        ..resultPhase = ExportPhase.error
        ..resultMessage = l.statusExportDoneNoFiles
        ..resultError = l.errorExportMissingOrUnusable
        ..resultErrorText = l.errorExportMissingOrUnusable;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      final retry = find.byKey(const ValueKey('wifi-export-retry'));
      expect(retry, findsOneWidget);
      await tester.tap(retry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(c.beginCalls, 2);
      expect(find.byKey(const ValueKey('wifi-result-title')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-export-primary')), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-close')), findsNothing);
      expect(
        find.text(l.wifiSheetHotspotInfoCard('WiFi-test')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wifi-join-oneclick-notice')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'partial result renders without overflow and in view across locales, '
    'themes, sizes and text scales',
    (tester) async {
      const sizes = [Size(800, 900), Size(390, 844)];
      final themeCases = <({AppLocale locale, ThemeData theme, String name})>[
        (locale: AppLocale.zh, theme: AppTheme.light, name: 'zh/light'),
        (locale: AppLocale.zh, theme: AppTheme.dark, name: 'zh/dark'),
        (locale: AppLocale.en, theme: AppTheme.light, name: 'en/light'),
        (locale: AppLocale.en, theme: AppTheme.dark, name: 'en/dark'),
      ];
      for (final size in sizes) {
        for (final themeCase in themeCases) {
          for (final scale in const [1.0, 1.3, 2.0]) {
            final label =
                '${themeCase.name} '
                '${size.width.toInt()}x${size.height.toInt()} scale $scale';
            final l = lookupAppLocalizations(Locale(themeCase.locale.name));
            final c = _ResultSheetController()
              ..resultVerified = true
              ..resultSavedPaths = const ['/tmp/w.opus']
              ..resultOutcomes = const [
                WifiExportFileOutcome(
                  fileName: 'i.opus',
                  status: WifiExportFileStatus.integrityFailed,
                ),
                WifiExportFileOutcome(
                  fileName: 'o.opus',
                  status: WifiExportFileStatus.ownershipUnconfirmed,
                ),
              ]
              ..resultRejectedPaths = const ['i.opus', 'o.opus']
              ..resultPhase = ExportPhase.done
              ..resultMessage = l.statusExportedFiles(1)
              ..resultStage = WifiAutoJoinStage.restored;
            addTearDown(c.dispose);

            // Drop the previous tree first: `pumpLocalized` reuses the
            // MaterialApp element, so a modal sheet left open would otherwise
            // survive into this combination.
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await openSheet(
              tester,
              c,
              locale: themeCase.locale,
              size: size,
              textScale: scale,
              theme: themeCase.theme,
            );

            expect(
              find.byKey(const ValueKey('wifi-result-title')),
              findsOneWidget,
              reason: '$label: the result title must be shown',
            );
            final toggle = find.byKey(
              const ValueKey('wifi-result-details-toggle'),
            );
            expect(
              toggle,
              findsOneWidget,
              reason: '$label: the collapsed details toggle must be shown',
            );
            await tester.tap(toggle);
            await tester.pump();
            expect(
              tester.takeException(),
              isNull,
              reason: '$label: the expanded result must not overflow',
            );

            expect(
              find.byKey(const ValueKey('wifi-export-close')),
              findsOneWidget,
              reason: label,
            );
            expect(
              find.byKey(const ValueKey('wifi-export-view-local')),
              findsOneWidget,
              reason: label,
            );
            expect(
              find.byKey(const ValueKey('wifi-result-title')),
              findsOneWidget,
              reason: label,
            );
            expect(
              find.byKey(const ValueKey('wifi-result-details-list')),
              findsOneWidget,
              reason: label,
            );

            if (scale == 1.0) {
              final conclusion = find.text(l.wifiResultSummaryPartial(1, 2));
              expect(
                conclusion.hitTestable(),
                findsOneWidget,
                reason: '$label: the conclusion is on screen',
              );
              final close = find.byKey(const ValueKey('wifi-export-close'));
              final viewLocal = find.byKey(
                const ValueKey('wifi-export-view-local'),
              );
              expect(
                close.hitTestable(),
                findsOneWidget,
                reason: '$label: close is on screen',
              );
              expect(
                viewLocal.hitTestable(),
                findsOneWidget,
                reason: '$label: view-local is on screen',
              );

              final sheetRect = tester.getRect(find.byType(BottomSheet));
              final viewRect = Offset.zero & size;
              for (final (name, rect) in [
                ('conclusion', tester.getRect(conclusion)),
                (
                  'title',
                  tester.getRect(
                    find.byKey(const ValueKey('wifi-result-title')),
                  ),
                ),
                ('close', tester.getRect(close)),
                ('view-local', tester.getRect(viewLocal)),
              ]) {
                expect(
                  _rectInside(rect, sheetRect),
                  isTrue,
                  reason: '$label: $name $rect outside the sheet $sheetRect',
                );
                expect(
                  _rectInside(rect, viewRect),
                  isTrue,
                  reason: '$label: $name $rect outside the view $viewRect',
                );
              }
            }
          }
        }
      }
    },
  );

  testWidgets(
    'details list scrolls independently while the header, toggle and footer '
    'stay fixed',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final outcomes = integrityOutcomes(29);
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const ['/tmp/w.opus']
        ..resultOutcomes = outcomes
        ..resultRejectedPaths = [for (final o in outcomes) o.fileName]
        ..resultPhase = ExportPhase.done
        ..resultMessage = l.statusExportedFiles(1)
        ..resultStage = WifiAutoJoinStage.restored;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      final toggle = find.byKey(const ValueKey('wifi-result-details-toggle'));
      expect(toggle, findsOneWidget);
      await tester.tap(toggle);
      await tester.pump();

      final header = tester.getRect(
        find.byKey(const ValueKey('wifi-result-header')),
      );
      final footer = tester.getRect(
        find.byKey(const ValueKey('wifi-result-footer')),
      );
      final toggleRect = tester.getRect(toggle);
      final row0 = tester.getTopLeft(find.text('rec0.opus')).dy;

      await tester.drag(
        find.byKey(const ValueKey('wifi-result-details-list')),
        const Offset(0, -120),
      );
      await tester.pump();

      expect(tester.getTopLeft(find.text('rec0.opus')).dy, lessThan(row0));
      expect(
        tester.getRect(find.byKey(const ValueKey('wifi-result-header'))),
        header,
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('wifi-result-footer'))),
        footer,
      );
      expect(tester.getRect(toggle), toggleRect);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ownership-only failure uses the not-confirmed caution result and is '
    'never retryable',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const []
        ..resultOutcomes = const [
          WifiExportFileOutcome(
            fileName: 'o.opus',
            status: WifiExportFileStatus.ownershipUnconfirmed,
          ),
        ]
        ..resultRejectedPaths = const ['o.opus']
        ..resultPhase = ExportPhase.error
        ..resultMessage = l.statusExportDoneNoFiles
        ..resultError = l.errorExportOwnershipUnconfirmed
        ..resultErrorText = l.errorExportOwnershipUnconfirmed;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(inSheet(find.text(l.wifiResultTitleNotConfirmed)), findsOneWidget);
      expect(find.text(l.wifiResultSummaryNotConfirmed(1)), findsOneWidget);
      expect(find.text(l.wifiResultSummaryMixed(1)), findsNothing);
      expect(find.text(l.wifiResultSummaryNoneSaved), findsNothing);
      expect(
        find.text(l.wifiResultReasonOwnershipUnconfirmed(1)),
        findsOneWidget,
      );
      expect(find.text(l.wifiResultReasonIntegrityFailed(1)), findsNothing);
      expect(find.text(l.wifiResultReasonWavConversionFailed(1)), findsNothing);
      expect(find.text(l.wifiResultReasonMissingOrUnusable(1)), findsNothing);
      expect(find.text(l.wifiResultNextStepCheckLibrary), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-retry')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-export-error')), findsOneWidget);

      final header = find.byKey(const ValueKey('wifi-result-header'));
      expect(header, findsOneWidget);
      final warning = find.descendant(
        of: header,
        matching: find.byIcon(Icons.warning_amber_rounded),
      );
      expect(warning, findsOneWidget);
      expect(tester.widget<Icon>(warning).color, AppThemeColors.light.warning);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byIcon(Icons.error_outline_rounded),
        ),
        findsNothing,
      );

      expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('wifi-export-view-local')),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);

      final toggle = find.byKey(const ValueKey('wifi-result-details-toggle'));
      expect(toggle, findsOneWidget);
      await tester.tap(toggle);
      await tester.pump();

      expect(
        find.byKey(const ValueKey('wifi-result-details-row-0')),
        findsOneWidget,
      );
      expect(find.text('o.opus'), findsOneWidget);
      final status = find.text(l.wifiResultStatusOwnershipUnconfirmed);
      expect(status, findsOneWidget);
      expect(
        tester.widget<Text>(status).style?.color,
        AppThemeColors.light.warning,
      );

      await tester.tap(find.byKey(const ValueKey('wifi-export-close')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(BottomSheet), findsNothing);
      expect(c.exportProgress.phase, ExportPhase.idle);
    },
  );

  testWidgets(
    'leaving the hotspot shows only the leaving line and a close button',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final gate = Completer<void>();
      final c = _ResultSheetController(gate: gate)
        ..verifyingHold = const ExportProgress(
          phase: ExportPhase.leaving,
          message: '正在离开设备热点',
        )
        ..resultVerified = true
        ..resultSavedPaths = const ['/tmp/w.opus']
        ..resultPhase = ExportPhase.done
        ..resultMessage = l.statusExportedFiles(1)
        ..resultStage = WifiAutoJoinStage.restored;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(find.byKey(const ValueKey('wifi-join-leaving')), findsOneWidget);
      expect(find.text(l.wifiSheetLeavingHotspot), findsOneWidget);
      expect(inSheet(find.text(l.wifiSheetTitleTransferring)), findsOneWidget);
      expect(
        inSheet(find.byKey(const ValueKey('wifi-export-close'))),
        findsOneWidget,
      );
      // The step checklist and the status line belong to the earlier stages.
      for (final step in [
        l.wifiSheetStep1Title,
        l.wifiSheetStep2Probing,
        l.wifiSheetStep2Connected,
        l.wifiSheetStep2Manual,
        l.wifiSheetStep3Title,
        l.wifiSheetStep3TransferringFallback,
      ]) {
        expect(find.text(step), findsNothing, reason: 'no $step while leaving');
      }
      expect(find.byKey(const ValueKey('wifi-join-status')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-export-cancel')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-result-title')), findsNothing);

      // Closing only pops the sheet; the export state survives for the banner.
      await tester.tap(find.byKey(const ValueKey('wifi-export-close')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(BottomSheet), findsNothing);
      expect(c.exportProgress.phase, ExportPhase.leaving);
      expect(tester.takeException(), isNull);
      gate.complete();
      await tester.pump();
    },
  );

  testWidgets(
    'a transfer that failed without per-file outcomes shows its own error '
    'once and offers a retry',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const transferError = '连接设备热点超时，请重试';
      final c = _ResultSheetController()
        ..resultVerified = true
        ..resultSavedPaths = const []
        ..resultOutcomes = const []
        ..resultRejectedPaths = const []
        ..resultPhase = ExportPhase.error
        ..resultMessage = l.statusExportDoneNoFiles
        ..resultError = transferError
        ..resultErrorText = transferError;
      addTearDown(c.dispose);
      await openSheet(tester, c);

      expect(inSheet(find.text(l.libraryExportIncomplete)), findsOneWidget);
      expect(find.text(l.wifiResultSummaryNoneSaved), findsOneWidget);
      expect(
        inSheet(find.text(transferError)),
        findsOneWidget,
        reason: 'the transfer error is the single reason line',
      );
      expect(find.text(l.wifiResultNextStepRetry), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-retry')), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('wifi-export-view-local')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('wifi-result-details-toggle')),
        findsNothing,
        reason: 'no file was flagged, so there are no details',
      );
      expect(find.byKey(const ValueKey('wifi-join-retry-leave')), findsNothing);
      expect(find.textContaining('未通过完整性校验'), findsNothing);
      expect(
        find.text(l.wifiSheetExportFailedNoFiles),
        findsNothing,
        reason: 'the specific transfer error wins over the generic line',
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('English copy stays grammatical for a single failed WAV copy', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('en'));
    final c = _ResultSheetController()
      ..resultVerified = true
      ..resultSavedPaths = const ['/tmp/w.opus']
      ..resultOutcomes = const [
        WifiExportFileOutcome(
          fileName: 'w.opus',
          status: WifiExportFileStatus.wavConversionFailed,
        ),
      ]
      ..resultRejectedPaths = const ['w.opus']
      ..resultPhase = ExportPhase.done
      ..resultMessage = l.statusExportedFiles(1);
    addTearDown(c.dispose);
    await openSheet(tester, c, locale: AppLocale.en);

    expect(
      find.text('WAV copy failed: 1. The originals were saved.'),
      findsOneWidget,
    );
    expect(find.textContaining('WAV copies failed'), findsNothing);
    expect(inSheet(find.text(l.wifiResultTitleSaved)), findsOneWidget);
    expect(find.text(l.wifiResultNextStepOriginalsKept), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-export-retry')), findsNothing);
  });
}
