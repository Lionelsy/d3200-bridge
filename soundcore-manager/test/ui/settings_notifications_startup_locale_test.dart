// Settings notifications and startup groups in Chinese and English.
//
// Notification rows use `notify*` keys; startup rows use `startup*` keys.
// Login-item status keeps the frozen `LoginItemState.label` and switches
// its detail to `LoginItemState.localizedDetail(l)` (frozen `loginItem*`
// keys), so this suite pins those frozen values instead of inventing new
// copy.

import 'dart:async';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;

class _FakeLoginItemService implements LoginItemService {
  _FakeLoginItemService(this.status);

  LoginItemState status;
  LoginItemState? statusAfterSet;
  Completer<LoginItemState>? readGate;
  Completer<LoginItemState>? setGate;
  int readCalls = 0;
  final List<bool> setRequests = [];
  int openCalls = 0;
  bool openResult = true;

  @override
  Future<LoginItemState> readStatus() async {
    readCalls++;
    final gate = readGate;
    if (gate != null) return gate.future;
    return status;
  }

  @override
  Future<LoginItemState> setEnabled(bool enabled) async {
    setRequests.add(enabled);
    final gate = setGate;
    if (gate != null) return gate.future;
    final next = statusAfterSet;
    if (next != null) status = next;
    return status;
  }

  @override
  Future<bool> openSystemSettings() async {
    openCalls++;
    return openResult;
  }
}

class _FakeWindowPreferencesService implements WindowPreferencesService {
  final List<Map<String, Object?>> calls = [];

  @override
  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  }) async {
    calls.add({
      'silentStart': silentStart,
      'hideOnClose': hideOnClose,
      'initial': initial,
    });
  }
}

Future<void> _settle(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump();
}

Future<void> _pump(
  WidgetTester tester,
  AppLocale locale, {
  required RecorderController controller,
}) async {
  await pumpLocalized(
    tester,
    SettingsScreen(key: UniqueKey()),
    locale: locale,
    size: const Size(720, 6000),
    controller: controller,
  );
}

String _loginStatusText(WidgetTester tester) =>
    tester
        .widget<Text>(find.byKey(const ValueKey('settings-login-item-status')))
        .data ??
    '';

List<String> _snackTexts(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)),
    )
    .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
    .toList();

bool _settingsReady() =>
    find
        .byKey(const ValueKey('settings-notify-master'))
        .evaluate()
        .isNotEmpty &&
    find
        .byKey(const ValueKey('settings-monitor-idle-sleep'))
        .evaluate()
        .isNotEmpty &&
    find
        .byKey(const ValueKey('settings-startup-group'))
        .evaluate()
        .isNotEmpty;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_notify_startup_locale_');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  testWidgets('zh: notification rows and startup group keep the Chinese copy', (
    tester,
  ) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: login,
    );
    addTearDown(c.dispose);
    await _pump(tester, AppLocale.zh, controller: c);
    await _settle(
      tester,
      () => _settingsReady() && c.loginItemState != null,
      reason: 'notifications and login item loaded',
    );

    for (final (key, title, subtitle) in <(String, String, String)>[
      (
        'settings-notify-master',
        zh.notifyMasterTitle,
        zh.notifyMasterSubtitle,
      ),
      (
        'settings-notify-recording-disconnected',
        zh.notifyRecordingInterruptedTitle,
        zh.notifyRecordingInterruptedSubtitle,
      ),
      (
        'settings-notify-low-battery',
        zh.notifyLowBatteryTitle,
        zh.notifyLowBatterySubtitle,
      ),
      (
        'settings-notify-bridge-unhealthy',
        zh.notifyBridgeUnhealthyTitle,
        zh.notifyBridgeUnhealthySubtitle,
      ),
      (
        'settings-notify-transcription-done',
        zh.notifyTranscriptionDoneTitle,
        zh.notifyTranscriptionDoneSubtitle,
      ),
      (
        'settings-notify-input-guard-paused',
        zh.notifyInputGuardPausedTitle,
        zh.notifyInputGuardPausedSubtitle,
      ),
      (
        'settings-alert-sound',
        zh.notifyAlertSoundTitle,
        zh.notifyAlertSoundSubtitle,
      ),
    ]) {
      final row = find.byKey(ValueKey(key));
      expect(row, findsOneWidget, reason: key);
      expect(
        find.descendant(of: row, matching: find.text(title)),
        findsOneWidget,
        reason: '$key title',
      );
      expect(
        find.descendant(of: row, matching: find.text(subtitle)),
        findsOneWidget,
        reason: '$key subtitle',
      );
    }
    for (final text in <String>[
      zh.settingsSectionStartup,
      zh.startupLaunchAtLoginTitle,
      zh.startupLaunchAtLoginSubtitle,
      zh.startupSilentStartTitle,
      zh.startupSilentStartSubtitle,
      zh.startupHideOnCloseTitle,
      zh.startupHideOnCloseSubtitleOn,
      zh.startupRefreshStatus,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(
      _loginStatusText(tester),
      const LoginItemState(status: LoginItemStatus.enabled).label,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: notification rows and startup group use the generated copy', (
    tester,
  ) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: login,
    );
    addTearDown(c.dispose);
    await _pump(tester, AppLocale.en, controller: c);
    await _settle(
      tester,
      () => _settingsReady() && c.loginItemState != null,
      reason: 'notifications and login item loaded',
    );

    expect(find.text(zh.notifyMasterTitle), findsNothing);
    for (final (key, title, subtitle) in <(String, String, String)>[
      (
        'settings-notify-master',
        en.notifyMasterTitle,
        en.notifyMasterSubtitle,
      ),
      (
        'settings-notify-recording-disconnected',
        en.notifyRecordingInterruptedTitle,
        en.notifyRecordingInterruptedSubtitle,
      ),
      (
        'settings-notify-low-battery',
        en.notifyLowBatteryTitle,
        en.notifyLowBatterySubtitle,
      ),
      (
        'settings-notify-bridge-unhealthy',
        en.notifyBridgeUnhealthyTitle,
        en.notifyBridgeUnhealthySubtitle,
      ),
      (
        'settings-notify-transcription-done',
        en.notifyTranscriptionDoneTitle,
        en.notifyTranscriptionDoneSubtitle,
      ),
      (
        'settings-notify-input-guard-paused',
        en.notifyInputGuardPausedTitle,
        en.notifyInputGuardPausedSubtitle,
      ),
      (
        'settings-alert-sound',
        en.notifyAlertSoundTitle,
        en.notifyAlertSoundSubtitle,
      ),
    ]) {
      final row = find.byKey(ValueKey(key));
      expect(row, findsOneWidget, reason: key);
      expect(
        find.descendant(of: row, matching: find.text(title)),
        findsOneWidget,
        reason: '$key title',
      );
      expect(
        find.descendant(of: row, matching: find.text(subtitle)),
        findsOneWidget,
        reason: '$key subtitle',
      );
    }
    for (final text in <String>[
      en.settingsSectionStartup,
      en.startupLaunchAtLoginTitle,
      en.startupLaunchAtLoginSubtitle,
      en.startupSilentStartTitle,
      en.startupSilentStartSubtitle,
      en.startupHideOnCloseTitle,
      en.startupHideOnCloseSubtitleOn,
      en.startupRefreshStatus,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(
      _loginStatusText(tester),
      const LoginItemState(status: LoginItemStatus.enabled).label,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: approval hint and open-login-items failure toast use '
      'generated copy', (tester) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.requiresApproval),
    );
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: login,
    );
    addTearDown(c.dispose);
    await _pump(tester, AppLocale.en, controller: c);
    await _settle(
      tester,
      () => _settingsReady() && c.loginItemState != null,
      reason: 'login item loaded',
    );

    final approval = find.byKey(const ValueKey('settings-login-item-approval'));
    expect(approval, findsOneWidget);
    expect(tester.widget<Text>(approval).data, en.startupLoginItemApprovalHint);
    expect(find.text(en.startupOpenLoginItems), findsOneWidget);
    expect(
      _loginStatusText(tester),
      const LoginItemState(status: LoginItemStatus.requiresApproval).label,
    );

    login.openResult = false;
    final openButton = find.byKey(const ValueKey('settings-open-login-items'));
    await tester.ensureVisible(openButton);
    await tester.pump();
    await tester.tap(openButton);
    await tester.pump();
    await _settle(
      tester,
      () => _snackTexts(tester).contains(en.startupOpenLoginItemsFailed),
      reason: 'open login items failure toast',
    );
    expect(login.openCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: login item error detail uses the frozen loginItem* copy', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final login = _FakeLoginItemService(
      const LoginItemState(
        status: LoginItemStatus.error,
        reason: LoginItemReason.operationFailed,
        errorText: 'EACCES',
      ),
    );
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: login,
    );
    addTearDown(c.dispose);
    await _pump(tester, AppLocale.en, controller: c);
    await _settle(
      tester,
      () =>
          c.loginItemState != null &&
          find
              .byKey(const ValueKey('settings-login-item-detail'))
              .evaluate()
              .isNotEmpty,
      reason: 'login item error detail rendered',
    );

    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-login-item-detail')))
          .data,
      en.loginItemOperationFailed('EACCES'),
    );
    expect(find.text(en.libraryRetry), findsOneWidget);
    expect(
      _loginStatusText(tester),
      const LoginItemState(status: LoginItemStatus.error).label,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: login item busy hint uses the generated copy', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final login =
        _FakeLoginItemService(
            const LoginItemState(status: LoginItemStatus.enabled),
          )
          ..setGate = Completer<LoginItemState>();
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: login,
    );
    addTearDown(c.dispose);
    await _pump(tester, AppLocale.en, controller: c);
    await _settle(
      tester,
      () => _settingsReady() && c.loginItemState != null,
      reason: 'login item loaded',
    );

    final sw = find.descendant(
      of: find.byKey(const ValueKey('settings-launch-at-login')),
      matching: find.byType(Switch),
    );
    await tester.tap(sw);
    await tester.pump();
    expect(c.loginItemBusy, isTrue);
    expect(_loginStatusText(tester), en.startupLoginItemBusy);

    login.setGate!.complete(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    await _settle(tester, () => !c.loginItemBusy, reason: 'login item settled');
    expect(
      _loginStatusText(tester),
      const LoginItemState(status: LoginItemStatus.enabled).label,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: login item status shows the generated busy hint while the '
      'first read is pending', (tester) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    expect(en.startupLoginItemLoading, isNotEmpty);
    expect(en.startupLoginItemLoading, isNot(zh.startupLoginItemLoading));
    final login =
        _FakeLoginItemService(
            const LoginItemState(status: LoginItemStatus.enabled),
          )
          ..readGate = Completer<LoginItemState>();
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: login,
    );
    addTearDown(c.dispose);
    await _pump(tester, AppLocale.en, controller: c);
    await _settle(
      tester,
      () => _settingsReady() && login.readCalls > 0,
      reason: 'first login item read started',
    );
    expect(c.loginItemState, isNull);
    expect(_loginStatusText(tester), en.startupLoginItemBusy);

    login.readGate!.complete(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    await _settle(
      tester,
      () => c.loginItemState != null,
      reason: 'login item loaded',
    );
    expect(
      _loginStatusText(tester),
      const LoginItemState(status: LoginItemStatus.enabled).label,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: hide-on-close off subtitle uses the generated copy', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final login = _FakeLoginItemService(
      const LoginItemState(status: LoginItemStatus.enabled),
    );
    final window = _FakeWindowPreferencesService();
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: login,
      windowPreferencesService: window,
    );
    addTearDown(c.dispose);
    await _pump(tester, AppLocale.en, controller: c);
    await _settle(
      tester,
      () => _settingsReady() && c.loginItemState != null,
      reason: 'settings loaded',
    );
    expect(find.text(en.startupHideOnCloseSubtitleOn), findsOneWidget);

    final sw = find.descendant(
      of: find.byKey(const ValueKey('settings-hide-on-close')),
      matching: find.byType(Switch),
    );
    await tester.tap(sw);
    await tester.pump();
    await _settle(
      tester,
      () =>
          !c.hideOnClose &&
          find.text(en.startupHideOnCloseSubtitleOff).evaluate().isNotEmpty,
      reason: 'hide-on-close off',
    );
    expect(find.text(en.startupHideOnCloseSubtitleOn), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
