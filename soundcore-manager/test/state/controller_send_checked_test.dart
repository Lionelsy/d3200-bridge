// `_sendChecked` contract through public controller commands: catalog labels
// render in the active locale, successful writes clear the prior error, a
// failed write rolls back only the optimistic label, and a timed-out
// interactive write reports the fixed localized no-response copy.

import 'dart:async';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

class _FakeBle extends FakeBleServiceBase {
  _FakeBle() : super(connectedFlag: true);

  final List<List<int>> writes = <List<int>>[];
  Completer<void>? hangNextWrite;
  Object? failNextWrite;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    final failure = failNextWrite;
    if (failure != null) {
      failNextWrite = null;
      throw failure;
    }
    final gate = hangNextWrite;
    if (gate != null) {
      hangNextWrite = null;
      await gate.future;
    }
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!connectionController.isClosed) connectionController.add(false);
  }
}

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('controller_send_checked_');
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

  RecorderController makeController(_FakeBle ble) {
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
    )..encryptReady = true;
    addTearDown(c.dispose);
    return c;
  }

  test('catalog label renders in zh then re-renders in en while pending',
      () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);
      final ble = _FakeBle();
      final gate = Completer<void>();
      ble.hangNextWrite = gate;
      final c = makeController(ble)
        ..connected = true
        ..phase = AppPhase.ready;

      final pending = c.syncTime();
      await _until(() => ble.writes.length == 1, reason: 'syncTime write');
      expect(c.statusMessage, l.statusSyncingClock);
      expect(c.statusMessage, M.syncingClock.text(l));
      expect(c.statusKind, isNull);
      expect(c.errorMessage, isNull);
      expect(c.phase, AppPhase.busy);

      // Locale switch mid-flight repaints the optimistic label.
      AppL10n.apply(locale == const Locale('zh')
          ? const Locale('en')
          : const Locale('zh'));
      c.retranslate();
      final other = locale == const Locale('zh') ? en : zh;
      expect(c.statusMessage, other.statusSyncingClock);

      gate.complete();
      await pending;
      expect(c.errorMessage, isNull);
      expect(c.statusMessage, other.statusSyncingClock);
      expect(ble.writes, hasLength(1));
    }
  });

  test('a successful write clears a stale error', () async {
    final ble = _FakeBle();
    final c = makeController(ble)
      ..connected = true
      ..phase = AppPhase.ready
      ..errorMessage = 'stale error';

    await c.syncTime();
    expect(c.errorMessage, isNull);
    expect(c.statusMessage, zh.statusSyncingClock);
    expect(ble.writes, hasLength(1));
  });

  test('setFindMy uses catalog labels for start and stop in zh and en',
      () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);
      final ble = _FakeBle();
      final c = makeController(ble)
        ..connected = true
        ..phase = AppPhase.ready;

      final startGate = Completer<void>();
      ble.hangNextWrite = startGate;
      final starting = c.setFindMy(true);
      await _until(() => ble.writes.length == 1, reason: 'setFindMy true');
      expect(ble.writes.single, DeviceCommands.setFindMy(true));
      expect(c.statusMessage, l.statusEnablingFindMy);
      expect(c.statusMessage, M.enablingFindMy.text(l));
      if (locale == const Locale('en')) {
        expect(c.statusMessage, isNot('正在开启查找…'));
      }
      expect(c.errorMessage, isNull);
      startGate.complete();
      await starting;

      final stopGate = Completer<void>();
      ble.hangNextWrite = stopGate;
      final stopping = c.setFindMy(false);
      await _until(() => ble.writes.length == 2, reason: 'setFindMy false');
      expect(ble.writes.last, DeviceCommands.setFindMy(false));
      expect(c.statusMessage, l.statusDisablingFindMy);
      expect(c.statusMessage, M.disablingFindMy.text(l));
      stopGate.complete();
      await stopping;
      expect(ble.writes, hasLength(2));
    }
  });

  test('a failed checked write rolls back the optimistic status label',
      () async {
    final ble = _FakeBle();
    final c = makeController(ble)
      ..connected = true
      ..phase = AppPhase.ready
      ..statusMessage = 'idle-sentinel';

    ble.failNextWrite = StateError('boom');
    await c.syncTime();

    expect(c.statusMessage, 'idle-sentinel');
    expect(c.statusMessage, isNot(M.syncingClock.text(zh)));
    expect(c.statusKind, isNull);
    expect(c.errorMessage, isNotNull);
    expect(c.phase, isNot(AppPhase.busy));

    ble.failNextWrite = StateError('boom-again');
    await c.setFindMy(true);
    expect(c.statusMessage, 'idle-sentinel');
    expect(c.statusMessage, isNot(M.enablingFindMy.text(zh)));
    expect(c.errorMessage, isNotNull);
  });

  test('a concurrent newer status is not rolled back by an earlier failure',
      () async {
    final ble = _FakeBle();
    final c = makeController(ble)
      ..connected = true
      ..phase = AppPhase.ready
      ..statusMessage = 'idle-sentinel';
    final gate = Completer<void>();
    ble.hangNextWrite = gate;

    final pending = c.syncTime();
    await _until(() => ble.writes.length == 1, reason: 'syncTime write');
    expect(c.statusMessage, zh.statusSyncingClock);

    // A newer flow publishes its own label while the write is pending.
    c.statusMessage = 'newer-status';
    gate.completeError(StateError('late failure'));
    await pending;

    expect(c.statusMessage, 'newer-status');
    expect(c.statusMessage, isNot('idle-sentinel'));
    expect(c.errorMessage, isNotNull);
  });

  test('a disconnected command reports the localized error and writes nothing',
      () async {
    for (final (locale, l) in [
      (const Locale('zh'), zh),
      (const Locale('en'), en),
    ]) {
      AppL10n.apply(locale);
      final ble = _FakeBle()..connectedFlag = false;
      final c = makeController(ble)
        ..connected = true
        ..phase = AppPhase.ready
        ..statusMessage = 'keep-me';

      await c.syncTime();
      expect(c.errorMessage, l.menuStateDisconnected);
      expect(c.statusMessage, 'keep-me');
      expect(ble.writes, isEmpty);
    }
  });

  testWidgets(
    'a timed-out interactive write restores the previous status and reports '
    'the fixed localized no-response copy',
    (tester) async {
      final ble = _FakeBle();
      final gate = Completer<void>();
      ble.hangNextWrite = gate;
      final c = makeController(ble)
        ..connected = true
        ..phase = AppPhase.ready
        ..statusMessage = 'idle-sentinel';

      final pending = c.syncTime();
      await _pumpUntil(tester, () => ble.writes.isNotEmpty);
      expect(c.statusMessage, zh.statusSyncingClock);

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await pending.timeout(const Duration(seconds: 2));

      expect(c.statusMessage, 'idle-sentinel');
      expect(c.statusMessage, isNot(zh.statusSyncingClock));
      expect(c.errorMessage, zh.errorDeviceNoResponse);
      expect(c.errorMessage, M.deviceNoResponse.text(zh));
      expect(c.phase, isNot(AppPhase.busy));
      expect(ble.connectedFlag, isFalse);
    },
  );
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

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() done, {
  Duration step = const Duration(milliseconds: 250),
  Duration limit = const Duration(seconds: 30),
}) async {
  var elapsed = Duration.zero;
  while (!done() && elapsed < limit) {
    await tester.pump(step);
    elapsed += step;
  }
}
