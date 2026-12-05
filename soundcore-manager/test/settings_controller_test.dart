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

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/app_test_root.dart';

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
      contains('guard #available(macOS 13.0, *)'),
      reason: 'macOS 12 must never load the macOS 13-only class',
    );
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

RecorderController _controller({
  bool loadPersistedState = false,
  LoginItemService? loginItemService,
  WindowPreferencesService? windowPreferencesService,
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
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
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

  @override
  Future<LoginItemState> readStatus() async {
    calls.add('status');
    statusReads++;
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
