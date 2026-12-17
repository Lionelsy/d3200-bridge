// Bridge-unhealthy notification policy and wiring.
//
// A failed bridge notifies immediately; a ready-but-limited bridge waits for
// the degraded grace period before notifying; a fully ready or idle bridge
// never notifies and cancels any pending grace timer. Causes are deduplicated
// independently of the retry suffix, and the production bridge service routes
// its health through the shared in-app notification facade.

import 'dart:io';

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_notify.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingSink extends SystemNotificationSink {
  final List<AppNotification> sent = <AppNotification>[];
  final List<bool> sound = <bool>[];

  @override
  Future<bool> send(AppNotification notification) async {
    sent.add(notification);
    return true;
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    sound.add(enabled);
  }
}

class _Scheduler {
  final List<(Duration, void Function())> calls =
      <(Duration, void Function())>[];

  void schedule(Duration delay, void Function() callback) {
    calls.add((delay, callback));
  }

  void fireLast() => calls.last.$2();
}

const String _profileLine = '[Bridge] audio profile=shirt';
const String _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const String _monitorListening =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';
const String _connected = '[Bridge] connected to 127.0.0.1:17890';
const String _monitorStartFailed =
    '[Bridge] monitor start failed: The operation could not be completed';

BridgeHealth _fold(List<String> lines) {
  var health = const BridgeHealth.starting();
  for (final line in lines) {
    health = nextBridgeHealth(health, line);
  }
  return health;
}

BridgeHealth _fullGreen() =>
    _fold([_profileLine, _engineReady, _monitorListening, _connected]);

BridgeHealth _degraded() => _fold([
  _profileLine,
  _engineReady,
  _monitorListening,
  _connected,
  _monitorStartFailed,
]);

BridgeHealth _idleHealth() => const BridgeHealth.ready(
  engineAxis: BridgeAxisState.up,
  tcpAxis: BridgeAxisState.up,
  readbackAxis: BridgeAxisState.idle,
);

const BridgeHealth _driverFailure = BridgeHealth.failed(
  detail: '未找到虚拟声卡 soundcore Work，请检查驱动',
  reason: '未找到虚拟声卡 soundcore Work，请检查驱动',
  nextStep: '重装驱动后重试',
  engineAxis: BridgeAxisState.down,
  failureKind: BridgeFailureKind.driver,
);

const BridgeHealth _tcpFailure = BridgeHealth.failed(
  detail: '无法连接 App 的音频通道，请检查端口是否被占用',
  reason: '无法连接 App 的音频通道，请检查端口是否被占用',
  nextStep: '释放 17890 端口再试',
  tcpAxis: BridgeAxisState.down,
  failureKind: BridgeFailureKind.tcpConnect,
);

const BridgeHealth _exitFailure = BridgeHealth.failed(
  detail: '桥接进程已退出，正在重试',
  failureKind: BridgeFailureKind.exit,
);

const BridgeHealth _exitFailureWithoutSuffix = BridgeHealth.failed(
  detail: '桥接进程已退出',
  failureKind: BridgeFailureKind.exit,
);

Future<void> _pumpNotifications() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('bridge_health_notify_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  group('bridgeUnhealthyCause', () {
    test('is stable, non-empty and separates failure kinds and reasons', () {
      final driver = bridgeUnhealthyCause(_driverFailure);
      final tcp = bridgeUnhealthyCause(_tcpFailure);
      final partial = const BridgeHealth.ready(engineAxis: BridgeAxisState.up);

      expect(driver, isNotEmpty);
      expect(driver, bridgeUnhealthyCause(_driverFailure));
      expect(driver, isNot(tcp));
      expect(
        driver,
        isNot(
          bridgeUnhealthyCause(
            const BridgeHealth.failed(
              detail: '另一个驱动错误',
              failureKind: BridgeFailureKind.driver,
            ),
          ),
        ),
      );
      expect(bridgeUnhealthyCause(partial), isNotEmpty);
      expect(bridgeUnhealthyCause(partial), isNot(driver));
      expect(
        bridgeUnhealthyCause(const BridgeHealth.failed(detail: '')),
        isNotEmpty,
      );
    });

    test('ignores the retrying suffix when comparing causes', () {
      expect(
        bridgeUnhealthyCause(_exitFailure),
        bridgeUnhealthyCause(_exitFailureWithoutSuffix),
      );
    });
  });

  group('BridgeHealthNotifier', () {
    test(
      'failed health notifies immediately and dedupes equivalent causes',
      () {
        final delivered = <BridgeHealth>[];
        final notifier = BridgeHealthNotifier(
          notify: delivered.add,
          schedule: (_, _) {},
        );
        addTearDown(notifier.dispose);

        notifier.observe(_exitFailure);
        expect(delivered, [_exitFailure]);

        notifier.observe(_exitFailureWithoutSuffix);
        expect(
          delivered,
          hasLength(1),
          reason: 'the retrying suffix must not defeat cause deduplication',
        );

        notifier.observe(_driverFailure);
        expect(delivered, hasLength(2));
        expect(delivered.last, _driverFailure);
      },
    );

    test('degraded health waits for the grace period before notifying', () {
      final scheduler = _Scheduler();
      final delivered = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: delivered.add,
        schedule: scheduler.schedule,
      );
      addTearDown(notifier.dispose);
      final degraded = _degraded();

      notifier.observe(degraded);
      expect(delivered, isEmpty);
      expect(scheduler.calls, hasLength(1));
      expect(
        scheduler.calls.single.$1,
        BridgeHealthNotifier.defaultDegradedGrace,
      );

      notifier.observe(degraded);
      expect(
        scheduler.calls,
        hasLength(1),
        reason: 'the same pending cause must not reschedule the timer',
      );

      scheduler.calls.single.$2();
      expect(delivered, [degraded]);

      notifier.observe(degraded);
      expect(delivered, hasLength(1));
      expect(scheduler.calls, hasLength(1));
    });

    test('a custom degraded grace is used for scheduling', () {
      final scheduler = _Scheduler();
      final delivered = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: delivered.add,
        degradedGrace: const Duration(seconds: 5),
        schedule: scheduler.schedule,
      );
      addTearDown(notifier.dispose);

      notifier.observe(_degraded());
      expect(scheduler.calls.single.$1, const Duration(seconds: 5));
      expect(delivered, isEmpty);
    });

    test('recovery within grace cancels the pending notification', () {
      final scheduler = _Scheduler();
      final delivered = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: delivered.add,
        schedule: scheduler.schedule,
      );
      addTearDown(notifier.dispose);
      final degraded = _degraded();

      notifier.observe(degraded);
      final staleCallback = scheduler.calls.single.$2;
      notifier.observe(_fullGreen());
      staleCallback();
      expect(
        delivered,
        isEmpty,
        reason: 'a cancelled grace callback must not notify after recovery',
      );

      notifier.observe(degraded);
      expect(scheduler.calls, hasLength(2));
      scheduler.fireLast();
      expect(delivered, [degraded]);

      // Recovery resets the notified cause: a later episode notifies again.
      notifier.observe(_fullGreen());
      notifier.observe(degraded);
      expect(scheduler.calls, hasLength(3));
      scheduler.fireLast();
      expect(delivered, hasLength(2));
    });

    test(
      'starting cancels a pending timer without re-arming a notified cause',
      () {
        final scheduler = _Scheduler();
        final delivered = <BridgeHealth>[];
        final notifier = BridgeHealthNotifier(
          notify: delivered.add,
          schedule: scheduler.schedule,
        );
        addTearDown(notifier.dispose);

        notifier.observe(_driverFailure);
        expect(delivered, hasLength(1));
        notifier.observe(const BridgeHealth.starting());
        notifier.observe(_driverFailure);
        expect(
          delivered,
          hasLength(1),
          reason: 'starting must not reset the already-notified cause',
        );

        notifier.observe(_degraded());
        expect(scheduler.calls, hasLength(1));
        final staleCallback = scheduler.calls.single.$2;
        notifier.observe(const BridgeHealth.starting());
        staleCallback();
        expect(delivered, hasLength(1));
      },
    );

    test(
      'idle and fully ready health never notify and cancel pending work',
      () {
        final scheduler = _Scheduler();
        final delivered = <BridgeHealth>[];
        final notifier = BridgeHealthNotifier(
          notify: delivered.add,
          schedule: scheduler.schedule,
        );
        addTearDown(notifier.dispose);

        notifier.observe(_idleHealth());
        notifier.observe(_fullGreen());
        expect(delivered, isEmpty);
        expect(scheduler.calls, isEmpty);

        notifier.observe(_degraded());
        final staleCallback = scheduler.calls.single.$2;
        notifier.observe(_idleHealth());
        staleCallback();
        expect(delivered, isEmpty);
      },
    );

    test(
      'dispose cancels an injected callback and silences later observations',
      () {
        final scheduler = _Scheduler();
        final delivered = <BridgeHealth>[];
        final notifier = BridgeHealthNotifier(
          notify: delivered.add,
          schedule: scheduler.schedule,
        );
        notifier.observe(_degraded());
        final callback = scheduler.calls.single.$2;
        notifier.dispose();
        callback();
        notifier.observe(_driverFailure);
        expect(delivered, isEmpty);
      },
    );

    test(
      'the default timer fires normally and is cancelled by dispose',
      () async {
        final delivered = <BridgeHealth>[];
        final firing = BridgeHealthNotifier(
          notify: delivered.add,
          degradedGrace: const Duration(milliseconds: 20),
        );
        addTearDown(firing.dispose);
        firing.observe(_degraded());
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(delivered, hasLength(1));

        final cancelled = <BridgeHealth>[];
        final disposing = BridgeHealthNotifier(
          notify: cancelled.add,
          degradedGrace: const Duration(milliseconds: 20),
        );
        disposing.observe(_degraded());
        disposing.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(cancelled, isEmpty);
      },
    );

    test('a failure during a pending degraded grace notifies immediately', () {
      final scheduler = _Scheduler();
      final delivered = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: delivered.add,
        schedule: scheduler.schedule,
      );
      addTearDown(notifier.dispose);

      notifier.observe(_degraded());
      final staleCallback = scheduler.calls.single.$2;
      notifier.observe(_driverFailure);
      expect(delivered, [_driverFailure]);

      staleCallback();
      expect(
        delivered,
        hasLength(1),
        reason: 'the failed bridge cancelled the pending degraded grace',
      );
    });

    test('a throwing sink does not escape observe or stop later causes', () {
      var calls = 0;
      final notifier = BridgeHealthNotifier(
        notify: (_) {
          calls++;
          if (calls == 1) throw StateError('sink failed');
        },
        schedule: (_, _) {},
      );
      addTearDown(notifier.dispose);

      expect(() => notifier.observe(_driverFailure), returnsNormally);
      expect(calls, 1);
      expect(() => notifier.observe(_tcpFailure), returnsNormally);
      expect(calls, 2);
    });
  });

  group('notifyBridgeUnhealthy', () {
    test('uses the failure reason as title and next step as body', () async {
      final sink = _RecordingSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
      );

      notifyBridgeUnhealthy(_driverFailure, notifications: notifications);
      await _pumpNotifications();

      expect(sink.sent, hasLength(1));
      final notification = sink.sent.single;
      expect(notification.kind, AppNotificationKind.bridgeUnhealthy);
      expect(notification.title, _driverFailure.reason);
      expect(notification.body, _driverFailure.nextStep);
    });

    test('different reasons are both delivered by the shared facade', () async {
      final sink = _RecordingSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
      );

      notifyBridgeUnhealthy(_driverFailure, notifications: notifications);
      await _pumpNotifications();
      notifyBridgeUnhealthy(_tcpFailure, notifications: notifications);
      await _pumpNotifications();

      expect(sink.sent, hasLength(2));
      expect(sink.sent.map((notification) => notification.title).toList(), [
        _driverFailure.reason,
        _tcpFailure.reason,
      ]);
    });

    test(
      'degraded ready health is delivered with its cause and next step',
      () async {
        final sink = _RecordingSink();
        final notifications = SystemNotifications.test(
          sink: sink,
          settings: () => const AppSettings(),
        );
        final degraded = _degraded();

        notifyBridgeUnhealthy(degraded, notifications: notifications);
        await _pumpNotifications();

        expect(sink.sent, hasLength(1));
        expect(sink.sent.single.kind, AppNotificationKind.bridgeUnhealthy);
        expect(sink.sent.single.title, degraded.reason);
        expect(sink.sent.single.body, degraded.nextStep);
      },
    );

    test('starting, idle and fully ready health send nothing', () async {
      final sink = _RecordingSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
      );

      notifyBridgeUnhealthy(
        const BridgeHealth.starting(),
        notifications: notifications,
      );
      notifyBridgeUnhealthy(_idleHealth(), notifications: notifications);
      notifyBridgeUnhealthy(_fullGreen(), notifications: notifications);
      await _pumpNotifications();

      expect(sink.sent, isEmpty);
    });

    test('the default notification instance receives the alert once', () async {
      final sink = _RecordingSink();
      SystemNotifications.debugOverrideInstance(
        SystemNotifications.test(
          sink: sink,
          settings: () => const AppSettings(),
        ),
      );
      addTearDown(() => SystemNotifications.debugOverrideInstance(null));

      notifyBridgeUnhealthy(_driverFailure);
      await _pumpNotifications();
      expect(sink.sent, hasLength(1));
      expect(sink.sent.single.kind, AppNotificationKind.bridgeUnhealthy);
      expect(sink.sent.single.title, _driverFailure.reason);

      notifyBridgeUnhealthy(_driverFailure);
      await _pumpNotifications();
      expect(
        sink.sent,
        hasLength(1),
        reason: 'the facade suppresses the same reason inside its window',
      );
    });

    test(
      'the production bridge service notifies through the shared facade',
      () async {
        final sink = _RecordingSink();
        SystemNotifications.debugOverrideInstance(
          SystemNotifications.test(
            sink: sink,
            settings: () => const AppSettings(),
          ),
        );
        addTearDown(() => SystemNotifications.debugOverrideInstance(null));

        final service = BridgeService.instance;
        service.handleLogLineForTesting('[Bridge] profile=shirt');
        service.handleLogLineForTesting('device not found: soundcore Work');
        await _pumpNotifications();

        expect(sink.sent, hasLength(1));
        expect(sink.sent.single.kind, AppNotificationKind.bridgeUnhealthy);
        expect(sink.sent.single.title, contains('虚拟声卡'));
        expect(sink.sent.single.body, contains('重装驱动'));
      },
    );
  });

  group('BridgeService health notifier wiring', () {
    test('forTesting observes failed, starting and degraded helper lines', () {
      final scheduler = _Scheduler();
      final delivered = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: delivered.add,
        schedule: scheduler.schedule,
      );
      addTearDown(notifier.dispose);
      final logs = <String>[];
      final service = BridgeService.forTesting(
        logSink: logs.add,
        profileFile: File('${temp.path}/audio_failed.json'),
        logFile: File('${temp.path}/bridge_failed.log'),
        healthNotifier: notifier,
      );

      service.handleLogLineForTesting('device not found: soundcore Work');
      expect(delivered, hasLength(1));
      expect(delivered.single.state, BridgeState.failed);
      expect(delivered.single.failureKind, BridgeFailureKind.driver);

      service.handleLogLineForTesting('[Bridge] profile=shirt');
      expect(delivered, hasLength(1), reason: 'starting must not notify');

      service.handleLogLineForTesting('device not found: soundcore Work');
      expect(
        delivered,
        hasLength(1),
        reason: 'the already-notified cause stays quiet across starting',
      );

      service.handleLogLineForTesting('engine start failed: boom');
      expect(delivered, hasLength(2));
      expect(delivered.last.failureKind, BridgeFailureKind.engineStart);
    });

    test('forTesting cancels stale degraded grace callbacks', () {
      final scheduler = _Scheduler();
      final delivered = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: delivered.add,
        schedule: scheduler.schedule,
      );
      addTearDown(notifier.dispose);
      final logs = <String>[];
      final service = BridgeService.forTesting(
        logSink: logs.add,
        profileFile: File('${temp.path}/audio_degraded.json'),
        logFile: File('${temp.path}/bridge_degraded.log'),
        healthNotifier: notifier,
      );

      service.handleLogLineForTesting('[Bridge] profile=shirt');
      service.handleLogLineForTesting('[Bridge] audio profile=shirt');
      expect(scheduler.calls, isNotEmpty);
      final staleCallback = scheduler.calls.first.$2;
      service.handleLogLineForTesting(_engineReady);
      service.handleLogLineForTesting(_connected);
      expect(delivered, isEmpty, reason: 'partial readiness waits for grace');
      service.handleLogLineForTesting(_monitorStartFailed);

      staleCallback();
      expect(
        delivered,
        isEmpty,
        reason: 'superseded grace callbacks must be ignored',
      );

      scheduler.fireLast();
      expect(delivered, hasLength(1));
      expect(delivered.single.readbackAxis, BridgeAxisState.degraded);
      expect(delivered.single.needsExplanation, isTrue);
    });

    test(
      'default forTesting service does not touch the shared notifications',
      () async {
        final sink = _RecordingSink();
        SystemNotifications.debugOverrideInstance(
          SystemNotifications.test(
            sink: sink,
            settings: () => const AppSettings(),
          ),
        );
        addTearDown(() => SystemNotifications.debugOverrideInstance(null));

        final logs = <String>[];
        final service = BridgeService.forTesting(
          logSink: logs.add,
          profileFile: File('${temp.path}/audio_isolated.json'),
          logFile: File('${temp.path}/bridge_isolated.log'),
        );

        service.handleLogLineForTesting('device not found: soundcore Work');
        await _pumpNotifications();

        expect(service.health.value.isFailed, isTrue);
        expect(sink.sent, isEmpty);
      },
    );
  });
}
