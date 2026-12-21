// Login-item outcomes returned by `RecorderController.setLaunchAtLogin` are
// rendered in the active locale instead of returning hard-coded Chinese copy.

import 'dart:async';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';
import '../support/notification_isolation.dart';

class _FakeLoginItemService implements LoginItemService {
  _FakeLoginItemService(this.state);

  LoginItemState state;
  LoginItemState? setResult;
  bool applySetToState = true;
  bool throwOnRead = false;
  bool throwOnSet = false;
  Completer<void>? readGate;
  Future<void>? onReadEntered;
  final List<String> calls = <String>[];

  @override
  Future<LoginItemState> readStatus() async {
    calls.add('status');
    final gate = readGate;
    if (gate != null) {
      readGate = null;
      await gate.future;
    }
    if (throwOnRead) throw StateError('read failed');
    return state;
  }

  @override
  Future<LoginItemState> setEnabled(bool enabled) async {
    calls.add('setEnabled:$enabled');
    if (throwOnSet) throw StateError('set failed');
    final result =
        setResult ??
        LoginItemState(
          status: enabled
              ? LoginItemStatus.enabled
              : LoginItemStatus.notRegistered,
        );
    if (applySetToState) state = result;
    return result;
  }

  @override
  Future<bool> openSystemSettings() async {
    calls.add('openSettings');
    return true;
  }
}

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('controller_login_item_locale_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    installNotificationIsolation();
    AppL10n.apply(const Locale('zh'));
  });

  tearDown(() {
    clearNotificationIsolation();
    AppL10n.apply(const Locale('zh'));
  });

  RecorderController makeController(_FakeLoginItemService fake) {
    final c = RecorderController(
      loadPersistedState: false,
      loginItemService: fake,
    );
    addTearDown(c.dispose);
    return c;
  }

  test('disposed controller reports the exiting message in the active locale',
      () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);
      final c = RecorderController(
        loadPersistedState: false,
        loginItemService: _FakeLoginItemService(
          const LoginItemState(status: LoginItemStatus.notRegistered),
        ),
      );
      c.dispose();
      final result = await c.setLaunchAtLogin(true);
      expect(result.ok, isFalse);
      expect(result.message, l.statusAppExiting);
    }
  });

  test('status-not-read, busy, unsupported and error refusals localize', () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);

      final unread = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      );
      final c = makeController(unread);
      final unreadResult = await c.setLaunchAtLogin(true);
      expect(unreadResult.ok, isFalse);
      expect(unreadResult.message, l.errorLoginItemStatusUnread);
      expect(unread.calls, isEmpty);

      final gate = Completer<void>();
      final busyFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      )..readGate = gate;
      final busy = makeController(busyFake);
      final refresh = busy.refreshLoginItemStatus();
      await _until(() => busy.loginItemBusy, reason: 'refresh busy');
      final busyResult = await busy.setLaunchAtLogin(true);
      expect(busyResult.ok, isFalse);
      expect(busyResult.message, l.errorLoginItemBusy);
      gate.complete();
      await refresh;
      expect(busy.loginItemBusy, isFalse);
      expect(busyFake.calls, ['status']);
    }
  });

  test('unsupported and error states use the localized detail or fallback',
      () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);

      final unsupportedFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.unsupported),
      );
      final unsupported = makeController(unsupportedFake);
      await unsupported.refreshLoginItemStatus();
      final r1 = await unsupported.setLaunchAtLogin(true);
      expect(r1.ok, isFalse);
      expect(r1.message, l.errorLoginItemUnsupported);
      expect(unsupportedFake.calls, ['status']);

      final errorFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.error),
      );
      final error = makeController(errorFake);
      await error.refreshLoginItemStatus();
      final r2 = await error.setLaunchAtLogin(true);
      expect(r2.ok, isFalse);
      expect(r2.message, l.errorLoginItemStatusError);

      final reasonFake = _FakeLoginItemService(
        const LoginItemState(
          status: LoginItemStatus.unsupported,
          reason: LoginItemReason.unavailable,
        ),
      );
      final reason = makeController(reasonFake);
      await reason.refreshLoginItemStatus();
      final r3 = await reason.setLaunchAtLogin(true);
      expect(r3.ok, isFalse);
      expect(r3.message, l.loginItemUnavailable);

      final opFake = _FakeLoginItemService(
        const LoginItemState(
          status: LoginItemStatus.error,
          reason: LoginItemReason.operationFailed,
          errorText: 'SMErrorDomain 3',
        ),
      );
      final op = makeController(opFake);
      await op.refreshLoginItemStatus();
      final r4 = await op.setLaunchAtLogin(true);
      expect(r4.ok, isFalse);
      expect(r4.message, l.loginItemOperationFailed('SMErrorDomain 3'));
    }
  });

  test('successful enable and disable report localized outcome copy', () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);

      final enableFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      )..setResult = const LoginItemState(status: LoginItemStatus.enabled);
      final enabling = makeController(enableFake);
      await enabling.refreshLoginItemStatus();
      final enabled = await enabling.setLaunchAtLogin(true);
      expect(enabled.ok, isTrue);
      expect(enabled.message, l.statusLoginItemEnabled);
      expect(enableFake.calls, ['status', 'setEnabled:true', 'status']);

      final disableFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      )..setResult = const LoginItemState(
          status: LoginItemStatus.notRegistered,
        );
      final disabling = makeController(disableFake);
      await disabling.refreshLoginItemStatus();
      final disabled = await disabling.setLaunchAtLogin(false);
      expect(disabled.ok, isTrue);
      expect(disabled.message, l.statusLoginItemDisabled);
      expect(disableFake.calls, ['status', 'setEnabled:false', 'status']);
    }
  });

  test('not-effective outcomes explain the system state in the active locale',
      () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);

      final ignoredEnable = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      )..applySetToState = false;
      final enabling = makeController(ignoredEnable);
      await enabling.refreshLoginItemStatus();
      final r1 = await enabling.setLaunchAtLogin(true);
      expect(r1.ok, isFalse);
      expect(r1.message, l.errorLoginItemNotEffective);

      final ignoredDisable = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.enabled),
      )..applySetToState = false;
      final disabling = makeController(ignoredDisable);
      await disabling.refreshLoginItemStatus();
      final r2 = await disabling.setLaunchAtLogin(false);
      expect(r2.ok, isFalse);
      expect(r2.message, l.errorLoginItemStillEnabled);
    }
  });

  test('read and set failures keep their localized operation details', () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);

      final readFailFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      )..throwOnRead = true;
      final readFail = makeController(readFailFake);
      await readFail.refreshLoginItemStatus();
      expect(readFail.loginItemState!.status, LoginItemStatus.error);
      expect(
        readFail.loginItemState!.detail,
        l.errorLoginItemReadFailed('Bad state: read failed'),
      );
      final r1 = await readFail.setLaunchAtLogin(true);
      expect(r1.ok, isFalse);
      expect(
        r1.message,
        l.errorLoginItemReadFailed('Bad state: read failed'),
      );

      final setFailFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      )..throwOnSet = true;
      final setFail = makeController(setFailFake);
      await setFail.refreshLoginItemStatus();
      final r2 = await setFail.setLaunchAtLogin(true);
      expect(r2.ok, isFalse);
      expect(r2.message, l.loginItemOperationFailed('Bad state: set failed'));

      final nextErrorFake = _FakeLoginItemService(
        const LoginItemState(status: LoginItemStatus.notRegistered),
      )..setResult = const LoginItemState(status: LoginItemStatus.error);
      final nextError = makeController(nextErrorFake);
      await nextError.refreshLoginItemStatus();
      final r3 = await nextError.setLaunchAtLogin(true);
      expect(r3.ok, isFalse);
      expect(r3.message, l.errorLoginItemSetFailed);
    }
  });
}

Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}
