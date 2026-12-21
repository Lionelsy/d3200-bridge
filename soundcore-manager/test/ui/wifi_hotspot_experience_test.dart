// One-click Wi-Fi export UI: sheet joining/leaving/completed/attention states,
// retry-auto visibility, the home attention banner and the menu-bar alarm
// (still the frozen 25-key snapshot).

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';

class _SheetController extends RecorderController {
  _SheetController() : super(loadPersistedState: false) {
    connected = true;
    files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
  }

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  bool autoJoin = true;
  WifiAutoJoinStage? openStage;
  ExportPhase openPhase = ExportPhase.awaitJoin;
  WifiAutoJoinStage? doneStage;
  bool awaitResult = false;
  int awaitCalls = 0;
  int continueCalls = 0;
  int retryAutoCalls = 0;
  int retryCleanupCalls = 0;
  int cancelCalls = 0;
  bool restoreUnconfirmed = false;

  @override
  bool get wifiHotspotRestoreUnconfirmed => restoreUnconfirmed;

  @override
  bool get wifiAutoJoinHotspot => autoJoin;

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: openPhase,
      message: openPhase == ExportPhase.leaving
          ? '导出完成，正在断开设备热点并恢复网络…'
          : '正在自动连接设备热点「${endpoint.ssid}」…',
      ssid: endpoint.ssid,
      password: endpoint.password,
      endpoint: endpoint,
      autoJoinStage: openStage,
    );
    notifyListeners();
    return endpoint;
  }

  @override
  Future<bool> awaitSoftApNetwork() async {
    awaitCalls++;
    return awaitResult;
  }

  @override
  Future<List<String>> continueWifiExport() async {
    continueCalls++;
    wifiExportVerified = true;
    wifiExportSavedPaths = const ['/tmp/1700000000.wav'];
    wifiExportRejectedPaths = const [];
    exportProgress = exportProgress.copyWith(
      phase: ExportPhase.done,
      message: '已导出 1 个完整文件',
      savedPaths: wifiExportSavedPaths,
      clearError: true,
      autoJoinStage: doneStage,
      clearAutoJoinStage: doneStage == null,
      verifyingIntegrity: false,
    );
    notifyListeners();
    return wifiExportSavedPaths;
  }

  @override
  Future<void> retryWifiAutoJoin() async {
    retryAutoCalls++;
  }

  @override
  Future<void> retryWifiHotspotCleanup() async {
    retryCleanupCalls++;
  }

  @override
  Future<void> cancelWifiExport() async {
    cancelCalls++;
  }
}

class _HangingBeginController extends _SheetController {
  final Completer<WifiEndpoint?> gate = Completer<WifiEndpoint?>();

  @override
  Future<WifiEndpoint?> beginWifiExport() => gate.future;
}

class _RecoveryController extends RecorderController {
  _RecoveryController() : super(loadPersistedState: false) {
    connected = true;
  }

  WifiHotspotRecoveryNotice? notice = WifiHotspotRecoveryNotice.restored;
  int dismissCalls = 0;

  @override
  WifiHotspotRecoveryNotice? get wifiHotspotRecoveryNotice => notice;

  @override
  void dismissWifiHotspotRecoveryNotice() {
    dismissCalls++;
    notice = null;
    notifyListeners();
  }
}

class _AttentionController extends RecorderController {
  _AttentionController() : super(loadPersistedState: false) {
    connected = true;
  }

  bool attention = true;
  bool restoreUnconfirmed = false;
  int retryCalls = 0;

  @override
  bool get wifiHotspotNeedsAttention => attention;

  @override
  bool get wifiHotspotRestoreUnconfirmed => restoreUnconfirmed;

  @override
  Future<void> retryWifiHotspotCleanup() async {
    retryCalls++;
  }
}

Future<void> _openSheet(
  WidgetTester tester,
  _SheetController controller, {
  required AppLocale locale,
}) async {
  final l = lookupAppLocalizations(
    Locale(locale == AppLocale.zh ? 'zh' : 'en'),
  );
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('joining and leaving sheet states show the one-click controls', (
    tester,
  ) async {
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      final l = lookupAppLocalizations(
        Locale(locale == AppLocale.zh ? 'zh' : 'en'),
      );
      final joining = _SheetController()..openStage = WifiAutoJoinStage.joining;
      addTearDown(joining.dispose);
      await _openSheet(tester, joining, locale: locale);
      expect(find.byKey(const ValueKey('wifi-join-oneclick-notice')), findsOneWidget);
      expect(find.text(l.wifiSheetOneClickNotice), findsOneWidget);
      expect(find.text(l.wifiSheetJoiningHotspot), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-join-switch-manual')), findsOneWidget);

      final leaving = _SheetController()
        ..openPhase = ExportPhase.leaving
        ..openStage = WifiAutoJoinStage.leaving;
      addTearDown(leaving.dispose);
      await _openSheet(tester, leaving, locale: locale);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('wifi-join-leaving')))
            .data,
        l.wifiSheetLeavingHotspot,
      );
      expect(find.byKey(const ValueKey('wifi-join-status')), findsNothing);
      expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
    }
  });

  testWidgets(
    'the sheet exposes notice, manual switch and cancel before the first join resolves',
    (tester) async {
      for (final locale in const [AppLocale.zh, AppLocale.en]) {
        final l = lookupAppLocalizations(
          Locale(locale == AppLocale.zh ? 'zh' : 'en'),
        );
        final c = _HangingBeginController();
        addTearDown(c.dispose);
        await _openSheet(tester, c, locale: locale);

        expect(find.byType(BottomSheet), findsOneWidget);
        expect(
          find.byKey(const ValueKey('wifi-join-oneclick-notice')),
          findsOneWidget,
        );
        expect(find.text(l.wifiSheetOneClickNotice), findsOneWidget);
        expect(
          find.byKey(const ValueKey('wifi-join-switch-manual')),
          findsOneWidget,
        );
        final cancel = find.byKey(const ValueKey('wifi-export-cancel'));
        expect(cancel, findsOneWidget);
        expect(find.text(l.wifiSheetCancelExport), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('wifi-join-switch-manual')));
        await tester.pump();
        expect(find.byKey(const ValueKey('wifi-join-switch-manual')), findsNothing);
        expect(find.text(l.wifiSheetCopyCredentials), findsOneWidget);

        await tester.tap(cancel);
        await tester.pumpAndSettle();
        expect(c.cancelCalls, 1);
        expect(find.byType(BottomSheet), findsNothing);

        c.gate.complete(c.endpoint);
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets('attention distinguishes unconfirmed restore from generic attention',
      (tester) async {
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      final l = lookupAppLocalizations(
        Locale(locale == AppLocale.zh ? 'zh' : 'en'),
      );
      final c = _SheetController()
        ..awaitResult = true
        ..doneStage = WifiAutoJoinStage.attention
        ..restoreUnconfirmed = true;
      addTearDown(c.dispose);
      await _openSheet(tester, c, locale: locale);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('wifi-join-network-status')),
          matching: find.text(l.wifiSheetNetworkAttentionRestore),
        ),
        findsOneWidget,
      );
    }
  });

  testWidgets('completed restored, left and attention states stay open with status',
      (tester) async {
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      final l = lookupAppLocalizations(
        Locale(locale == AppLocale.zh ? 'zh' : 'en'),
      );
      for (final stage in const [
        WifiAutoJoinStage.restored,
        WifiAutoJoinStage.left,
        WifiAutoJoinStage.attention,
      ]) {
        final c = _SheetController()
          ..awaitResult = true
          ..doneStage = stage;
        addTearDown(c.dispose);
        await _openSheet(tester, c, locale: locale);
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget, reason: '$stage');
        expect(find.byKey(const ValueKey('wifi-join-network-status')), findsOneWidget);
        final expected = stage == WifiAutoJoinStage.attention
            ? l.wifiSheetNetworkAttention
            : stage == WifiAutoJoinStage.restored
            ? l.wifiSheetNetworkRestored
            : l.wifiSheetNetworkLeftHotspot;
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('wifi-join-network-status')),
            matching: find.text(expected),
          ),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('wifi-export-primary')), findsNothing);
        if (stage == WifiAutoJoinStage.attention) {
          expect(find.byKey(const ValueKey('wifi-join-retry-leave')), findsOneWidget);
          await tester.tap(find.byKey(const ValueKey('wifi-join-retry-leave')));
          await tester.pump();
          expect(c.retryCleanupCalls, 1);
        } else {
          expect(find.byKey(const ValueKey('wifi-join-retry-leave')), findsNothing);
          expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
        }
      }
    }
  });

  testWidgets('retry automatic connection follows the auto-join mode', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('en'));
    final auto = _SheetController()..autoJoin = true;
    addTearDown(auto.dispose);
    await _openSheet(tester, auto, locale: AppLocale.en);
    expect(find.byKey(const ValueKey('wifi-join-retry-auto')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('wifi-join-retry-auto')));
    await tester.pump();
    expect(auto.retryAutoCalls, 1);
    expect(find.text(l.wifiSheetRetryAutoJoin), findsOneWidget);

    final manual = _SheetController()..autoJoin = false;
    addTearDown(manual.dispose);
    await _openSheet(tester, manual, locale: AppLocale.en);
    expect(find.byKey(const ValueKey('wifi-join-retry-auto')), findsNothing);
  });

  testWidgets('home recovery banner shows restored/left copy and dismisses', (
    tester,
  ) async {
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      final l = lookupAppLocalizations(
        Locale(locale == AppLocale.zh ? 'zh' : 'en'),
      );
      final c = _RecoveryController();
      addTearDown(c.dispose);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await pumpLocalized(
        tester,
        const Scaffold(body: FilesBody()),
        locale: locale,
        size: const Size(800, 1100),
        controller: c,
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('files-hotspot-recovery-banner')),
        findsOneWidget,
      );
      expect(
        find.text(l.wifiStartupRecoveryRestoredNotice),
        findsOneWidget,
      );

      c.notice = WifiHotspotRecoveryNotice.left;
      c.notifyListeners();
      await tester.pump();
      expect(find.text(l.wifiStartupRecoveryLeftNotice), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('files-hotspot-recovery-dismiss')),
      );
      await tester.pump();
      expect(c.dismissCalls, 1);
      expect(
        find.byKey(const ValueKey('files-hotspot-recovery-banner')),
        findsNothing,
      );
    }
  });

  testWidgets('home attention banner offers retry and Wi-Fi settings', (
    tester,
  ) async {
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      final l = lookupAppLocalizations(
        Locale(locale == AppLocale.zh ? 'zh' : 'en'),
      );
      final c = _AttentionController();
      addTearDown(c.dispose);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await pumpLocalized(
        tester,
        const Scaffold(body: FilesBody()),
        locale: locale,
        size: const Size(800, 1100),
        controller: c,
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('files-hotspot-attention-banner')), findsOneWidget);
      expect(find.text(l.wifiSheetNetworkAttention), findsOneWidget);
      expect(find.byKey(const ValueKey('files-hotspot-attention-settings')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('files-hotspot-attention-retry')));
      await tester.pump();
      expect(c.retryCalls, 1);

      c.attention = false;
      c.notifyListeners();
      await tester.pump();
      expect(find.byKey(const ValueKey('files-hotspot-attention-banner')), findsNothing);
    }
  });

  testWidgets('restore-unconfirmed attention uses the restore-specific copy', (
    tester,
  ) async {
    for (final locale in const [AppLocale.zh, AppLocale.en]) {
      final l = lookupAppLocalizations(
        Locale(locale == AppLocale.zh ? 'zh' : 'en'),
      );
      final c = _AttentionController()..restoreUnconfirmed = true;
      addTearDown(c.dispose);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await pumpLocalized(
        tester,
        const Scaffold(body: FilesBody()),
        locale: locale,
        size: const Size(800, 1100),
        controller: c,
      );
      await tester.pump();
      expect(find.text(l.wifiSheetNetworkAttentionRestore), findsOneWidget);
      expect(find.text(l.wifiSheetNetworkAttention), findsNothing);
    }
  });

  test('menu bar error surfaces attention without adding a JSON key', () {
    final c = _AttentionController();
    addTearDown(c.dispose);
    final en = lookupAppLocalizations(const Locale('en'));
    final zh = lookupAppLocalizations(const Locale('zh'));
    final snapshotEn = MenuBarSnapshot.fromController(c, l10n: en);
    expect(snapshotEn.error, en.wifiSheetNetworkAttention);
    expect(snapshotEn.toJson().keys, hasLength(25));
    expect(snapshotEn.toJson()['error'], en.wifiSheetNetworkAttention);
    expect(
      MenuBarSnapshot.fromController(c, l10n: zh).error,
      zh.wifiSheetNetworkAttention,
    );

    c.restoreUnconfirmed = true;
    expect(
      MenuBarSnapshot.fromController(c, l10n: en).error,
      en.wifiSheetNetworkAttentionRestore,
    );
    expect(
      MenuBarSnapshot.fromController(c, l10n: zh).error,
      zh.wifiSheetNetworkAttentionRestore,
    );
    expect(
      MenuBarSnapshot.fromController(c, l10n: en).toJson().keys,
      hasLength(25),
    );

    c.errorMessage = '录音失败';
    expect(MenuBarSnapshot.fromController(c, l10n: en).error, '录音失败');

    c
      ..errorMessage = null
      ..attention = false;
    expect(MenuBarSnapshot.fromController(c, l10n: en).error, isNull);
  });
}
