// Controller/platform contract for the 「启动与窗口」 settings.
//
// The rendered page, the three defaults and the visible SnackBar are covered
// by `settings_startup_test.dart`. This file pins the parts a widget test
// cannot isolate cleanly:
//   * AppSettings adoption and native window-preference sync;
//   * strict save failure -> rollback + failure result (the UI then shows the
//     message; it never sees a successful result);
//   * login-item switch state is the system answer, re-read after every
//     register/unregister request;
//   * the MethodChannel decoding contract.
//
// No test can reach SMAppService: controller tests inject a fake
// LoginItemService, and adapter tests replace the platform handler with a mock
// MethodChannel handler. A source guard keeps the native binding confined to
// the test-guarded adapter.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;
late File _settingsFile;

const MethodChannel _loginItemChannel = MethodChannel(
  MethodChannelLoginItemService.channelName,
);
const MethodChannel _windowChannel = MethodChannel(
  MethodChannelWindowPreferencesService.channelName,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_controller_');
    _settingsFile = _root.settingsFile;
  });

  setUp(() async {
    AudioInputService.debugResetInstanceState();
    await AppSettingsStore.debugDrainPendingWrites();
    AppSettingsStore.debugFileOverride = _settingsFile;
    await _settingsFile.parent.create(recursive: true);
    await _deleteSettingsArtifacts();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(_loginItemChannel, null)
      ..setMockMethodCallHandler(_windowChannel, null);
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  // ── defaults / persistence / native sync ─────────────────────────────

  group('controller window preferences', () {
    test('default to silentStart=false and hideOnClose=true', () {
      final c = _controller();
      addTearDown(c.dispose);

      expect(c.silentStart, isFalse);
      expect(c.hideOnClose, isTrue);
      expect(c.settingsReady, isTrue);
    });

    test(
      'login item has no persisted default: unknown until macOS answers',
      () {
        final c = _controller();
        addTearDown(c.dispose);

        expect(
          c.loginItemState,
          isNull,
          reason:
              'AppSettings must not store a launchAtLogin intent; an intent '
              'must never be displayed as a system result',
        );
        expect(c.loginItemBusy, isFalse);
      },
    );

    test(
      'persisted preferences are adopted and pushed to native once',
      () async {
        await AppSettingsStore.save(
          const AppSettings(silentStart: true, hideOnClose: false),
          strict: true,
        );
        final window = _FakeWindowPreferencesService();
        final c = _controller(
          loadPersistedState: true,
          windowPreferencesService: window,
        );
        addTearDown(c.dispose);

        await _until(() => c.settingsReady, reason: 'settings load');

        expect(c.silentStart, isTrue);
        expect(c.hideOnClose, isFalse);
        await _until(() => window.calls.isNotEmpty, reason: 'initial apply');
        final apply = window.calls.single;
        expect(apply.initial, isTrue);
        expect(apply.silentStart, isTrue);
        expect(apply.hideOnClose, isFalse);
      },
    );

    test('persisted autoGenerateWav is adopted', () async {
      await AppSettingsStore.save(
        const AppSettings(autoGenerateWav: true),
        strict: true,
      );
      final c = _controller(
        loadPersistedState: true,
        windowPreferencesService: _FakeWindowPreferencesService(),
      );
      addTearDown(c.dispose);

      await _until(() => c.settingsReady, reason: 'settings load');

      expect(c.autoGenerateWav, isTrue);
    });

    test('setAutoGenerateWav persists the opt-in', () async {
      final c = _controller();
      addTearDown(c.dispose);

      expect(c.autoGenerateWav, isFalse);
      c.setAutoGenerateWav(true);
      expect(c.autoGenerateWav, isTrue);

      // The setter is fire-and-forget; let `_persistSettings` reach the store
      // before draining the queued write.
      await pumpEventQueue();
      await AppSettingsStore.debugDrainPendingWrites();

      expect((await AppSettingsStore.load()).autoGenerateWav, isTrue);
    });

    test(
      'a missing settings file applies the safe defaults to native',
      () async {
        final window = _FakeWindowPreferencesService();
        final c = _controller(
          loadPersistedState: true,
          windowPreferencesService: window,
        );
        addTearDown(c.dispose);

        await _until(() => c.settingsReady, reason: 'settings load');

        expect(c.silentStart, isFalse);
        expect(c.hideOnClose, isTrue);
        await _until(() => window.calls.isNotEmpty, reason: 'initial apply');
        final apply = window.calls.single;
        expect(apply.initial, isTrue);
        expect(apply.silentStart, isFalse);
        expect(apply.hideOnClose, isTrue);
      },
    );

    test(
      'a corrupt settings file fails closed and applies safe defaults',
      () async {
        await _settingsFile.writeAsString(
          '{"autoDeleteDeviceRecordings":true,"silentStart":true,',
        );
        final window = _FakeWindowPreferencesService();
        final c = _controller(
          loadPersistedState: true,
          windowPreferencesService: window,
        );
        addTearDown(c.dispose);

        await _until(() => c.settingsReady, reason: 'settings load');

        expect(c.autoDeleteDeviceRecordings, isFalse);
        expect(c.silentStart, isFalse);
        expect(c.hideOnClose, isTrue);
        await _until(() => window.calls.isNotEmpty, reason: 'initial apply');
        expect(window.calls.single.silentStart, isFalse);
        expect(window.calls.single.hideOnClose, isTrue);
      },
    );

    test(
      'setSilentStart persists then updates native with initial:false',
      () async {
        final window = _FakeWindowPreferencesService();
        final c = _controller(windowPreferencesService: window);
        addTearDown(c.dispose);

        final result = await c.setSilentStart(true);

        expect(result.ok, isTrue);
        expect(c.silentStart, isTrue);
        await _until(() => window.calls.isNotEmpty, reason: 'native apply');
        expect(window.calls.single.initial, isFalse);
        expect(window.calls.single.silentStart, isTrue);
        expect(window.calls.single.hideOnClose, isTrue);

        final json = jsonDecode(
          await _settingsFile.readAsString(),
        ) as Map<String, dynamic>;
        expect(json['silentStart'], isTrue);
        expect(
          json,
          isNot(contains('hideOnClose')),
          reason: 'the default true value is not written',
        );
        expect((await AppSettingsStore.load()).silentStart, isTrue);
      },
    );

    test(
      'setHideOnClose persists then updates native with initial:false',
      () async {
        final window = _FakeWindowPreferencesService();
        final c = _controller(windowPreferencesService: window);
        addTearDown(c.dispose);

        final result = await c.setHideOnClose(false);

        expect(result.ok, isTrue);
        expect(c.hideOnClose, isFalse);
        await _until(() => window.calls.isNotEmpty, reason: 'native apply');
        expect(window.calls.single.initial, isFalse);
        expect(window.calls.single.silentStart, isFalse);
        expect(window.calls.single.hideOnClose, isFalse);

        final json = jsonDecode(
          await _settingsFile.readAsString(),
        ) as Map<String, dynamic>;
        expect(json['hideOnClose'], isFalse);
        expect(json, isNot(contains('silentStart')));
        expect((await AppSettingsStore.load()).hideOnClose, isFalse);
      },
    );

    test('a same-value setter is a no-op that reports success', () async {
      final window = _FakeWindowPreferencesService();
      final c = _controller(windowPreferencesService: window);
      addTearDown(c.dispose);

      final silent = await c.setSilentStart(false);
      final hide = await c.setHideOnClose(true);

      expect(silent.ok, isTrue);
      expect(hide.ok, isTrue);
      expect(window.calls, isEmpty, reason: 'nothing changed, nothing to push');
      expect(await _settingsFile.exists(), isFalse);
    });

    test(
      'a failed save rolls both setters back and reports the error',
      () async {
        // A directory at <settings>.tmp makes the atomic write fail before the
        // rename, so the target file is never created or replaced.
        await Directory('${_settingsFile.path}.tmp').create();
        final window = _FakeWindowPreferencesService();
        final c = _controller(windowPreferencesService: window);
        addTearDown(c.dispose);

        final silent = await c.setSilentStart(true);
        expect(silent.ok, isFalse);
        expect(silent.message, contains('保存失败'));
        expect(
          silent.message,
          contains('FileSystemException'),
          reason: 'the UI must show the real failure, not a generic success',
        );
        expect(
          c.silentStart,
          isFalse,
          reason: 'the in-memory value must roll back',
        );

        final hide = await c.setHideOnClose(false);
        expect(hide.ok, isFalse);
        expect(hide.message, contains('保存失败'));
        expect(
          c.hideOnClose,
          isTrue,
          reason: 'the in-memory value must roll back',
        );

        expect(
          window.calls,
          isEmpty,
          reason: 'an unsaved preference never reaches native',
        );
        expect(await _settingsFile.exists(), isFalse);
      },
    );
  });

  // ── login item: system truth, fake adapter, no SMAppService ───────────

  group('controller login item state', () {
    test('refresh is read-only and maps each system status', () async {
      final cases = <(LoginItemStatus, bool, bool)>[
        (LoginItemStatus.enabled, true, true),
        (LoginItemStatus.requiresApproval, true, true),
        (LoginItemStatus.notRegistered, false, true),
        (LoginItemStatus.unsupported, false, false),
        (LoginItemStatus.error, false, false),
      ];

      for (final (status, enabled, toggle) in cases) {
        final fake = _FakeLoginItemService(status);
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);

        await c.refreshLoginItemStatus();

        expect(c.loginItemState!.status, status);
        expect(c.loginItemState!.isEnabled, enabled, reason: '$status switch');
        expect(c.loginItemState!.canToggle, toggle, reason: '$status toggle');
        expect(fake.statusReads, 1);
        expect(
          fake.setEnabledCalls,
          0,
          reason: 'a refresh must never register or unregister',
        );
      }
    });

    test(
      'a status read failure becomes an error, never an enabled switch',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.enabled)
          ..throwOnRead = true;
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);

        await c.refreshLoginItemStatus();

        expect(c.loginItemState!.status, LoginItemStatus.error);
        expect(c.loginItemState!.isEnabled, isFalse);
        expect(c.loginItemState!.canToggle, isFalse);
        expect(c.loginItemBusy, isFalse);
      },
    );

    test('before the first status read, setting is refused', () async {
      final fake = _FakeLoginItemService(LoginItemStatus.notRegistered);
      final c = _controller(loginItemService: fake);
      addTearDown(c.dispose);

      final result = await c.setLaunchAtLogin(true);

      expect(result.ok, isFalse);
      expect(result.message, contains('尚未读取'));
      expect(fake.setEnabledCalls, 0);
    });

    test(
      'enabling only succeeds when the system reports it as enabled',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.notRegistered);
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();

        fake.setResult = const LoginItemState(status: LoginItemStatus.enabled);
        final result = await c.setLaunchAtLogin(true);

        expect(result.ok, isTrue);
        expect(fake.setEnabledCalls, 1);
        expect(fake.calls, ['status', 'setEnabled:true', 'status']);
        expect(c.loginItemState!.status, LoginItemStatus.enabled);
        expect(c.loginItemState!.isEnabled, isTrue);
        expect(c.loginItemBusy, isFalse);
      },
    );

    test(
      'disabling only succeeds when the system no longer reports it',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.enabled);
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();

        fake.setResult = const LoginItemState(
          status: LoginItemStatus.notRegistered,
        );
        final result = await c.setLaunchAtLogin(false);

        expect(result.ok, isTrue);
        expect(fake.calls, ['status', 'setEnabled:false', 'status']);
        expect(c.loginItemState!.status, LoginItemStatus.notRegistered);
        expect(c.loginItemState!.isEnabled, isFalse);
      },
    );

    test(
      'a registration that the system ignores is not shown as success',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.notRegistered)
          ..applySetToStatus = false;
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();

        final result = await c.setLaunchAtLogin(true);

        expect(result.ok, isFalse);
        expect(result.message, contains('未生效'));
        expect(c.loginItemState!.status, LoginItemStatus.notRegistered);
        expect(c.loginItemState!.isEnabled, isFalse);
      },
    );

    test('a failed request still re-reads and reports system truth', () async {
      final fake = _FakeLoginItemService(LoginItemStatus.notRegistered)
        ..throwOnSet = true;
      final c = _controller(loginItemService: fake);
      addTearDown(c.dispose);
      await c.refreshLoginItemStatus();

      final result = await c.setLaunchAtLogin(true);

      expect(result.ok, isFalse);
      expect(fake.setEnabledCalls, 1);
      expect(c.loginItemState!.status, LoginItemStatus.notRegistered);
      expect(c.loginItemState!.isEnabled, isFalse);
      expect(c.loginItemBusy, isFalse);
    });

    test(
      'requiresApproval counts as registered and stays toggleable',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.notRegistered);
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();

        fake.setResult = const LoginItemState(
          status: LoginItemStatus.requiresApproval,
          detail: '请在系统设置中允许本 App。',
        );
        final result = await c.setLaunchAtLogin(true);

        expect(result.ok, isTrue);
        expect(c.loginItemState!.status, LoginItemStatus.requiresApproval);
        expect(c.loginItemState!.isEnabled, isTrue);
        expect(c.loginItemState!.canToggle, isTrue);
        expect(c.loginItemState!.label, '已注册，等待系统允许');
      },
    );

    test('unsupported and error refuse without touching the system', () async {
      for (final status in <LoginItemStatus>[
        LoginItemStatus.unsupported,
        LoginItemStatus.error,
      ]) {
        final fake = _FakeLoginItemService(status, detail: '手动处理指引');
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();
        fake.calls.clear();

        final result = await c.setLaunchAtLogin(true);

        expect(result.ok, isFalse, reason: '$status');
        expect(result.message, contains('手动处理指引'), reason: '$status');
        expect(fake.setEnabledCalls, 0, reason: '$status must not register');
        expect(fake.calls, isEmpty);
      }
    });

    test('openLoginItemsSettings delegates to the adapter', () async {
      final fake = _FakeLoginItemService(LoginItemStatus.requiresApproval)
        ..openResult = true;
      final c = _controller(loginItemService: fake);
      addTearDown(c.dispose);

      expect(await c.openLoginItemsSettings(), isTrue);
      expect(fake.calls, ['openSettings']);
    });

    test(
      'a silent refresh keeps the visible busy state false and notifies once '
      'at the end',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.notRegistered);
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();
        expect(c.loginItemState!.status, LoginItemStatus.notRegistered);

        var notifications = 0;
        c.addListener(() => notifications++);
        final gate = Completer<LoginItemState>();
        fake.readGate = gate;
        final refresh = c.refreshLoginItemStatus(silent: true);
        expect(
          c.loginItemBusy,
          isFalse,
          reason: 'a silent refresh has no visible busy state',
        );
        expect(
          notifications,
          0,
          reason: 'a silent refresh does not notify when it starts',
        );
        await Future<void>.delayed(Duration.zero);
        expect(fake.statusReads, 2, reason: 'the silent read started');
        expect(c.loginItemBusy, isFalse);
        expect(notifications, 0);
        expect(fake.setEnabledCalls, 0);

        gate.complete(const LoginItemState(status: LoginItemStatus.enabled));
        await refresh;
        expect(c.loginItemState!.status, LoginItemStatus.enabled);
        expect(c.loginItemBusy, isFalse);
        expect(
          notifications,
          1,
          reason: 'one notification when the silent refresh ends',
        );
        expect(fake.setEnabledCalls, 0);
      },
    );

    test(
      'a silent refresh before any status is known behaves visibly',
      () async {
        final gate = Completer<LoginItemState>();
        final fake = _FakeLoginItemService(LoginItemStatus.enabled)
          ..readGate = gate;
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        var notifications = 0;
        c.addListener(() => notifications++);

        final refresh = c.refreshLoginItemStatus(silent: true);
        expect(
          c.loginItemBusy,
          isTrue,
          reason: 'with no known status yet it behaves like a visible read',
        );
        expect(
          notifications,
          1,
          reason: 'a visible read notifies when it starts',
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          c.loginItemBusy,
          isTrue,
          reason: 'still visibly busy while the read is in flight',
        );
        expect(c.loginItemState, isNull);
        expect(notifications, 1);

        gate.complete(const LoginItemState(status: LoginItemStatus.enabled));
        await refresh;
        expect(c.loginItemBusy, isFalse);
        expect(c.loginItemState!.status, LoginItemStatus.enabled);
        expect(
          notifications,
          2,
          reason: 'a visible read notifies at start and end',
        );
      },
    );

    test(
      'a toggle pressed during a silent refresh waits for it and then toggles',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.notRegistered);
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();
        expect(c.loginItemState!.status, LoginItemStatus.notRegistered);

        fake.calls.clear();
        final gate = Completer<LoginItemState>();
        fake.readGate = gate;
        final refresh = c.refreshLoginItemStatus(silent: true);
        expect(fake.calls, const ['status'], reason: 'the silent read started');
        expect(c.loginItemBusy, isFalse);

        final toggle = c.setLaunchAtLogin(false);
        await Future<void>.delayed(Duration.zero);
        expect(
          fake.setEnabledCalls,
          0,
          reason: 'the toggle waits for the in-flight silent refresh',
        );
        expect(fake.calls, const ['status']);

        gate.complete(const LoginItemState(status: LoginItemStatus.enabled));
        await refresh;
        final result = await toggle;
        expect(
          result.ok,
          isTrue,
          reason: 'the toggle proceeds after the silent refresh',
        );
        expect(fake.calls, const ['status', 'setEnabled:false', 'status']);
        expect(c.loginItemState!.status, LoginItemStatus.notRegistered);
        expect(c.loginItemBusy, isFalse);
      },
    );

    test(
      'refreshes during a toggle or visible refresh hit the latch and a toggle '
      'during a visible refresh is still refused',
      () async {
        final fake = _FakeLoginItemService(LoginItemStatus.notRegistered);
        final c = _controller(loginItemService: fake);
        addTearDown(c.dispose);
        await c.refreshLoginItemStatus();

        // Any refresh during a toggle is a no-op (the latch).
        fake.calls.clear();
        final toggleGate = Completer<LoginItemState>();
        fake.readGate = toggleGate;
        final toggle = c.setLaunchAtLogin(true);
        await Future<void>.delayed(Duration.zero);
        expect(fake.calls, const ['setEnabled:true', 'status']);
        expect(c.loginItemBusy, isTrue);
        final readsDuringToggle = fake.statusReads;
        await c.refreshLoginItemStatus(silent: true);
        await c.refreshLoginItemStatus();
        expect(
          fake.statusReads,
          readsDuringToggle,
          reason: 'the toggle holds the latch',
        );
        expect(c.loginItemBusy, isTrue);
        toggleGate.complete(
          const LoginItemState(status: LoginItemStatus.enabled),
        );
        final toggled = await toggle;
        expect(toggled.ok, isTrue);
        expect(c.loginItemState!.status, LoginItemStatus.enabled);
        expect(c.loginItemBusy, isFalse);

        // A toggle during a visible refresh is refused as busy, unchanged.
        fake.calls.clear();
        final setsBeforeRefusal = fake.setEnabledCalls;
        final visibleGate = Completer<LoginItemState>();
        fake.readGate = visibleGate;
        final visible = c.refreshLoginItemStatus();
        expect(c.loginItemBusy, isTrue);
        expect(fake.calls, const ['status']);
        final readsDuringVisible = fake.statusReads;
        await c.refreshLoginItemStatus(silent: true);
        expect(
          fake.statusReads,
          readsDuringVisible,
          reason: 'the visible refresh holds the latch',
        );
        final refused = await c.setLaunchAtLogin(false);
        expect(refused.ok, isFalse);
        expect(refused.message, contains('正在处理登录项状态'));
        expect(
          fake.setEnabledCalls,
          setsBeforeRefusal,
          reason: 'a refused toggle sends nothing',
        );
        expect(fake.calls, const ['status']);
        visibleGate.complete(
          const LoginItemState(status: LoginItemStatus.enabled),
        );
        await visible;
        expect(c.loginItemBusy, isFalse);
      },
    );

    test('a failing silent read ends in the error state', () async {
      final fake = _FakeLoginItemService(LoginItemStatus.enabled);
      final c = _controller(loginItemService: fake);
      addTearDown(c.dispose);
      await c.refreshLoginItemStatus();
      expect(c.loginItemState!.status, LoginItemStatus.enabled);

      var notifications = 0;
      c.addListener(() => notifications++);
      fake.throwOnRead = true;
      await c.refreshLoginItemStatus(silent: true);
      expect(c.loginItemState!.status, LoginItemStatus.error);
      expect(c.loginItemState!.isEnabled, isFalse);
      expect(c.loginItemBusy, isFalse);
      expect(
        notifications,
        1,
        reason: 'the failure is only published when the silent read ends',
      );
    });

    test('disposing while a toggle waits for a silent refresh fails without '
        'sending', () async {
      final fake = _FakeLoginItemService(LoginItemStatus.enabled);
      final c = _controller(loginItemService: fake);
      await c.refreshLoginItemStatus();
      expect(c.loginItemState!.status, LoginItemStatus.enabled);

      final gate = Completer<LoginItemState>();
      fake.readGate = gate;
      final refresh = c.refreshLoginItemStatus(silent: true);
      final toggle = c.setLaunchAtLogin(false);
      await Future<void>.delayed(Duration.zero);
      expect(fake.setEnabledCalls, 0, reason: 'the toggle is still waiting');

      c.dispose();
      gate.complete(const LoginItemState(status: LoginItemStatus.enabled));
      final result = await toggle;
      await refresh;
      expect(
        result.ok,
        isFalse,
        reason: 'dispose wins over the waiting toggle',
      );
      expect(fake.setEnabledCalls, 0, reason: 'nothing is sent after dispose');
      expect(fake.calls, const [
        'status',
        'status',
      ], reason: 'only the two reads');
      expect(c.loginItemBusy, isFalse);
    });
  });

  // ── MethodChannel adapter (mock handler; no native dispatch) ──────────

  group('MethodChannelLoginItemService', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final service = MethodChannelLoginItemService(channel: _loginItemChannel);

    test('decodes all five statuses plus raw SMAppService values', () async {
      final cases = <(Object?, LoginItemStatus)>[
        ('enabled', LoginItemStatus.enabled),
        ('requiresApproval', LoginItemStatus.requiresApproval),
        ('notRegistered', LoginItemStatus.notRegistered),
        ('notFound', LoginItemStatus.notRegistered),
        ('unsupported', LoginItemStatus.unsupported),
        ('error', LoginItemStatus.error),
        ('unexpected', LoginItemStatus.error),
        (1, LoginItemStatus.enabled),
        (2, LoginItemStatus.requiresApproval),
        (0, LoginItemStatus.notRegistered),
        (3, LoginItemStatus.notRegistered),
      ];

      for (final (raw, expected) in cases) {
        messenger.setMockMethodCallHandler(_loginItemChannel, (call) async {
          expect(call.method, MethodChannelLoginItemService.statusMethod);
          return {'status': raw, 'detail': '  detail  '};
        });

        final state = await service.readStatus();

        expect(state.status, expected, reason: 'raw=$raw');
        expect(state.detail, 'detail');
      }
    });

    test('accepts a bare status string', () async {
      messenger.setMockMethodCallHandler(
        _loginItemChannel,
        (call) async => 'enabled',
      );

      final state = await service.readStatus();

      expect(state.status, LoginItemStatus.enabled);
      expect(state.detail, isNull);
    });

    test('a missing native handler is unsupported, not success', () async {
      messenger.setMockMethodCallHandler(_loginItemChannel, null);

      final state = await service.readStatus();

      expect(state.status, LoginItemStatus.unsupported);
      expect(state.detail, contains('系统设置'));
    });

    test(
      'a platform error is exposed as error with message and code',
      () async {
        messenger.setMockMethodCallHandler(_loginItemChannel, (call) async {
          throw PlatformException(
            code: 'kSMErrorInvalidSignature',
            message: 'signature invalid',
          );
        });

        final state = await service.readStatus();

        expect(state.status, LoginItemStatus.error);
        expect(state.detail, contains('signature invalid'));
        expect(state.detail, contains('kSMErrorInvalidSignature'));
      },
    );

    test('setEnabled uses the documented method and argument shape', () async {
      MethodCall? seen;
      messenger.setMockMethodCallHandler(_loginItemChannel, (call) async {
        seen = call;
        return {'status': 'enabled'};
      });

      final state = await service.setEnabled(true);

      expect(seen!.method, MethodChannelLoginItemService.setEnabledMethod);
      expect(seen!.arguments, {'enabled': true});
      expect(state.status, LoginItemStatus.enabled);
    });

    test(
      'openSettings reports whether the system accepted the request',
      () async {
        messenger.setMockMethodCallHandler(_loginItemChannel, (call) async {
          expect(call.method, MethodChannelLoginItemService.openSettingsMethod);
          return true;
        });
        expect(await service.openSystemSettings(), isTrue);

        messenger.setMockMethodCallHandler(_loginItemChannel, (call) async {
          return false;
        });
        expect(await service.openSystemSettings(), isFalse);

        messenger.setMockMethodCallHandler(_loginItemChannel, null);
        expect(await service.openSystemSettings(), isFalse);
      },
    );
  });

  // ── MethodChannel window-preference adapter ───────────────────────────

  group('MethodChannelWindowPreferencesService', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final service = MethodChannelWindowPreferencesService(
      channel: _windowChannel,
    );

    test('apply sends the documented method and arguments', () async {
      MethodCall? seen;
      messenger.setMockMethodCallHandler(_windowChannel, (call) async {
        seen = call;
        return null;
      });

      await service.apply(silentStart: true, hideOnClose: false, initial: true);

      expect(seen!.method, MethodChannelWindowPreferencesService.applyMethod);
      expect(seen!.arguments, {
        'silentStart': true,
        'hideOnClose': false,
        'initial': true,
      });
    });

    test('a missing native handler is a no-op', () async {
      messenger.setMockMethodCallHandler(_windowChannel, null);

      await expectLater(
        service.apply(silentStart: true, hideOnClose: false, initial: false),
        completes,
      );
    });

    test(
      'a platform error is swallowed (window preferences are best effort)',
      () async {
        messenger.setMockMethodCallHandler(_windowChannel, (call) async {
          throw PlatformException(code: 'window', message: 'apply failed');
        });

        await expectLater(
          service.apply(silentStart: false, hideOnClose: true, initial: true),
          completes,
        );
      },
    );
  });

  // ── regression guard: the adapter is the only SMAppService user ───────

  test('native SMAppService is confined to the test-guarded adapter', () {
    final runner = Directory('macos/Runner');
    final hits = <String>[];
    for (final entity in runner.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.swift')) continue;
      if (entity.readAsStringSync().contains('SMAppService')) {
        hits.add(entity.path);
      }
    }

    expect(hits, [
      'macos/Runner/LoginItemService.swift',
    ], reason: 'one adapter owns the only native login-item binding');

    final adapter = File('macos/Runner/LoginItemService.swift')
        .readAsStringSync();
    expect(adapter, contains('refuseRealRegistrationUnderTests'));
    expect(adapter, contains('XCTestConfigurationFilePath'));
    expect(
      adapter,
      isNot(contains('#available(macOS')),
      reason: 'the macOS 14 baseline calls SMAppService directly',
    );
    expect(
      adapter,
      isNot(contains('macos12')),
      reason: 'the removed macOS 12 reason code must not linger in the adapter',
    );
    expect(adapter, contains('SMAppService.mainApp.register()'));
    expect(adapter, contains('SMAppService.mainApp.unregister()'));
    expect(adapter, contains('SMAppService.openSystemSettingsLoginItems()'));
  });

  // ── preference-key persistence and the default-input seed ────────────

  group('preference keys survive controller saves', () {
    const seededPreferences = AppSettings(
      systemNotificationsEnabled: false,
      notifyRecordingDisconnected: false,
      notifyLowBattery: false,
      notifyBridgeUnhealthy: false,
      notifyTranscriptionDone: false,
      notifyInputGuardPaused: false,
      alertSoundEnabled: false,
      autoRestoreDefaultInput: true,
      monitorSleepWhenIdle: true,
      wifiJoinMode: WifiJoinMode.manual,
      listPaneWidth: 321.5,
      silentStart: false,
    );

    void expectPreferences(AppSettings loaded) {
      expect(loaded.systemNotificationsEnabled, isFalse);
      expect(loaded.notifyRecordingDisconnected, isFalse);
      expect(loaded.notifyLowBattery, isFalse);
      expect(loaded.notifyBridgeUnhealthy, isFalse);
      expect(loaded.notifyTranscriptionDone, isFalse);
      expect(loaded.notifyInputGuardPaused, isFalse);
      expect(loaded.alertSoundEnabled, isFalse);
      expect(loaded.autoRestoreDefaultInput, isTrue);
      expect(loaded.monitorSleepWhenIdle, isTrue);
      expect(loaded.wifiJoinMode, WifiJoinMode.manual);
      expect(loaded.listPaneWidth, 321.5);
    }

    test('saving one controller preference keeps all eleven keys', () async {
      await AppSettingsStore.save(seededPreferences);
      final fakeAudio = _FakeAudioInputService();
      final c = _controller(
        loadPersistedState: true,
        audioInputService: fakeAudio,
      );
      addTearDown(c.dispose);
      await _until(() => c.settingsReady, reason: 'settings load');

      expect(fakeAudio.seedAutoRestoreCalls, 1);
      expect(fakeAudio.autoRestoreValue, isTrue);

      final result = await c.setSilentStart(true);
      expect(result.ok, isTrue);
      await AppSettingsStore.debugDrainPendingWrites();

      final loaded = await AppSettingsStore.load();
      expect(loaded.silentStart, isTrue);
      expectPreferences(loaded);
    });

    test('legacy pending-delete writeback keeps all eleven keys and seeds',
        () async {
      await AppSettingsStore.save(
        seededPreferences.copyWith(pendingDeviceDeletes: const [424242]),
      );
      final fakeAudio = _FakeAudioInputService();
      final c = _controller(
        loadPersistedState: true,
        audioInputService: fakeAudio,
      );
      addTearDown(c.dispose);
      await _until(() => c.settingsReady, reason: 'settings load');
      expect(fakeAudio.seedAutoRestoreCalls, 1);
      expect(fakeAudio.autoRestoreValue, isTrue);
      await AppSettingsStore.debugDrainPendingWrites();

      final loaded = await AppSettingsStore.load();
      expect(loaded.pendingDeviceDeletes, isEmpty);
      expectPreferences(loaded);
    });

    test('source: persist routes through update() and copyWith()', () {
      final body = _stripComments(
        _methodBody(_controllerSource(), '_persistSettings'),
      );
      expect(body, contains('AppSettingsStore.update('));
      expect(body, contains('copyWith('));
    });

    test('source: persist never snapshots the whole settings object', () {
      final body = _stripComments(
        _methodBody(_controllerSource(), '_persistSettings'),
      );
      expect(body, isNot(contains('AppSettingsStore.save(')));
    });

    test('source: load seeds the default-input switch before first persist',
        () {
      final body = _stripComments(
        _methodBody(_controllerSource(), '_loadPersistedSettings'),
      );
      final seed = RegExp(
        r'seedAutoRestoreDefaultInput\s*\(\s*s\.autoRestoreDefaultInput\s*\)',
      ).firstMatch(body);
      expect(
        seed,
        isNotNull,
        reason: 'load adopts the persisted auto-restore default',
      );
      final persist = RegExp(r'_persistSettings\s*\(').firstMatch(body);
      expect(
        persist,
        isNotNull,
        reason: 'legacy pending-delete writeback still saves',
      );
      expect(
        seed!.start,
        lessThan(persist!.start),
        reason: 'the seed must run before the first settings write',
      );
    });
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

RecorderController _controller({
  bool loadPersistedState = false,
  LoginItemService? loginItemService,
  WindowPreferencesService? windowPreferencesService,
  AudioInputService? audioInputService,
}) {
  return RecorderController(
    loadPersistedState: loadPersistedState,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: loadPersistedState
        ? () async => (bound: false, device: null, info: null)
        : null,
    loginItemService: loginItemService,
    windowPreferencesService:
        windowPreferencesService ?? _FakeWindowPreferencesService(),
    audioInputService: audioInputService,
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
}

/// Reads the controller library: the parent file plus every part in
/// `lib/state/recorder_controller/`, joined in deterministic order (parent
/// first, then parts sorted by path).
String _controllerSource() {
  final parts = Directory('lib/state/recorder_controller')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    'lib/state/recorder_controller.dart',
    ...parts.map((file) => file.path),
  ].map((path) => File(path).readAsStringSync()).join('\n');
}

/// Removes Dart line/block comments so source assertions ignore prose.
String _stripComments(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    final ch = source[i];
    final next = i + 1 < source.length ? source[i + 1] : '';
    if (ch == '/' && next == '/') {
      while (i < source.length && source[i] != '\n') {
        i++;
      }
      continue;
    }
    if (ch == '/' && next == '*') {
      final end = source.indexOf('*/', i + 2);
      i = end < 0 ? source.length : end + 2;
      out.write(' ');
      continue;
    }
    out.write(ch);
    i++;
  }
  return out.toString();
}

/// Extracts one async method body with brace matching that skips comments and
/// plain string literals.
String _methodBody(String source, String name) {
  final signature = source.indexOf('Future<void> $name(');
  if (signature < 0) fail('missing method $name');
  final asyncStart = source.indexOf('async {', signature);
  if (asyncStart < 0) fail('missing async body for $name');
  final open = source.indexOf('{', asyncStart);
  var depth = 0;
  var i = open;
  while (i < source.length) {
    final ch = source[i];
    final next = i + 1 < source.length ? source[i + 1] : '';
    if (ch == '/' && next == '/') {
      final end = source.indexOf('\n', i + 2);
      i = end < 0 ? source.length : end + 1;
      continue;
    }
    if (ch == '/' && next == '*') {
      final end = source.indexOf('*/', i + 2);
      i = end < 0 ? source.length : end + 2;
      continue;
    }
    if (ch == "'" || ch == '"') {
      final quote = ch;
      i++;
      while (i < source.length) {
        if (source[i] == '\\') {
          i += 2;
          continue;
        }
        if (source[i] == quote) {
          i++;
          break;
        }
        i++;
      }
      continue;
    }
    if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      depth--;
      if (depth == 0) return source.substring(open, i + 1);
    }
    i++;
  }
  fail('unterminated method body for $name');
}

Future<void> _deleteSettingsArtifacts() async {
  for (final path in <String>[
    _settingsFile.path,
    '${_settingsFile.path}.tmp',
    '${_settingsFile.path}.legacy.bak',
    '${_settingsFile.path}.corrupt.bak',
  ]) {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }
}

Future<void> _until(
  bool Function() predicate, {
  String? reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _FakeWindowPreferencesService implements WindowPreferencesService {
  final List<({bool silentStart, bool hideOnClose, bool initial})> calls = [];

  @override
  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  }) async {
    calls.add((
      silentStart: silentStart,
      hideOnClose: hideOnClose,
      initial: initial,
    ));
  }

  @override
  Future<bool> startWindowDrag() async => false;

  @override
  Future<bool> titlebarDoubleClick() async => false;
}

class _FakeLoginItemService implements LoginItemService {
  _FakeLoginItemService(this.status, {this.detail});

  LoginItemStatus status;
  String? detail;
  LoginItemState? setResult;
  bool applySetToStatus = true;
  bool throwOnSet = false;
  bool throwOnRead = false;
  bool openResult = true;
  int statusReads = 0;
  int setEnabledCalls = 0;
  final List<String> calls = [];

  /// When set, the next [readStatus] call waits on this gate and returns the
  /// state it completes with; the call itself is recorded immediately.
  Completer<LoginItemState>? readGate;

  @override
  Future<LoginItemState> readStatus() async {
    calls.add('status');
    statusReads++;
    final gate = readGate;
    if (gate != null) {
      readGate = null;
      return gate.future;
    }
    if (throwOnRead) throw StateError('read failed');
    return LoginItemState(status: status, detail: detail);
  }

  @override
  Future<LoginItemState> setEnabled(bool enabled) async {
    calls.add('setEnabled:$enabled');
    setEnabledCalls++;
    if (throwOnSet) throw StateError('set failed');
    final result =
        setResult ??
        LoginItemState(
          status: enabled
              ? LoginItemStatus.enabled
              : LoginItemStatus.notRegistered,
          detail: detail,
        );
    if (applySetToStatus) {
      status = result.status;
      detail = result.detail;
    }
    return result;
  }

  @override
  Future<bool> openSystemSettings() async {
    calls.add('openSettings');
    return openResult;
  }
}

class _FakeAudioInputService implements AudioInputService {
  AudioInputStatus refreshResult = const AudioInputStatus.unknown();
  bool setDefaultResult = false;
  bool openSettingsResult = true;
  bool autoRestoreValue = false;
  int seedAutoRestoreCalls = 0;

  @override
  void start(void Function(AudioInputStatus) onChange) {}

  @override
  void stop() {}

  @override
  Future<AudioInputStatus> refresh() async => refreshResult;

  @override
  Future<bool> setDefault() async => setDefaultResult;

  @override
  Future<bool> openSettings() async => openSettingsResult;

  @override
  bool get autoRestoreDefaultInput => autoRestoreValue;

  @override
  Future<bool> ensureAutoRestoreLoaded() async => autoRestoreValue;

  @override
  Future<void> setAutoRestoreDefaultInput(bool value) async {
    autoRestoreValue = value;
  }

  @override
  void seedAutoRestoreDefaultInput(bool value) {
    seedAutoRestoreCalls++;
    autoRestoreValue = value;
  }

  @override
  void dispose() {}
}
