// One-click hotspot lifecycle: S1/S2/S3 prepare classification,
// leave (L) retries and escalation, restore (R) matrix, crash-journal startup
// recovery and the fast shutdown hook. All platform calls go through a fake.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/wifi_network_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

WifiNetworkStatus _named(String ssid) => WifiNetworkStatus(
  supported: true,
  poweredOn: true,
  ssidState: WifiSsidState.known,
  ssid: ssid,
  associated: true,
  canDisassociate: true,
);

WifiNetworkStatus _unnamed() => const WifiNetworkStatus(
  supported: true,
  poweredOn: true,
  ssidState: WifiSsidState.unnamed,
  associated: true,
  canDisassociate: true,
);

WifiNetworkStatus _notAssociated() => const WifiNetworkStatus(
  supported: true,
  poweredOn: true,
  ssidState: WifiSsidState.notAssociated,
  associated: false,
  canDisassociate: true,
);

WifiNetworkStatus _off({bool supported = true}) => WifiNetworkStatus(
  supported: supported,
  poweredOn: false,
  ssidState: supported
      ? WifiSsidState.notAssociated
      : WifiSsidState.unknown,
  associated: false,
  canDisassociate: supported,
);

class _FakePlatform implements WifiNetworkPlatform {
  _FakePlatform(this.status);

  WifiNetworkStatus status;
  final List<String> events = <String>[];
  int capabilityCalls = 0;
  int joinCalls = 0;
  int associateCalls = 0;
  int disassociateCalls = 0;
  final List<String> associates = <String>[];
  WifiJoinResult joinResult = WifiJoinResult.joined;
  Future<void> Function(String ssid)? onJoin;
  Future<WifiDisassociateResult> Function()? onDisassociate;

  @override
  Future<WifiNetworkStatus> capability() async {
    capabilityCalls++;
    return status;
  }

  @override
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  }) async {
    joinCalls++;
    events.add('join');
    final gate = onJoin;
    if (gate != null) await gate(ssid);
    if (joinResult == WifiJoinResult.joined) {
      status = _named(ssid);
    }
    return joinResult;
  }

  @override
  Future<bool> associateSaved({required String ssid}) async {
    associateCalls++;
    associates.add(ssid);
    events.add('associate:$ssid');
    status = _named(ssid);
    return true;
  }

  @override
  Future<WifiDisassociateResult> disassociate() async {
    disassociateCalls++;
    events.add('disassociate');
    final handler = onDisassociate;
    if (handler != null) return handler();
    status = _notAssociated();
    return const WifiDisassociateResult(ok: true, stillAssociated: false);
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  if (condition()) return;
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  late Directory temp;
  late File journalFile;
  late WifiHotspotSessionJournalStore journal;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('anker_hotspot_service_');
    journalFile = File(
      p.join(temp.path, WifiHotspotSessionJournalStore.fileName),
    );
    journal = WifiHotspotSessionJournalStore(resolveFile: () async => journalFile);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  WifiNetworkService service(
    _FakePlatform platform, {
    int leaveAttempts = 2,
    Duration restoreWait = const Duration(milliseconds: 12),
  }) => WifiNetworkService(
    platform: platform,
    capabilityTimeout: const Duration(milliseconds: 60),
    joinTimeout: const Duration(milliseconds: 60),
    restoreTimeout: const Duration(milliseconds: 60),
    confirmTimeout: const Duration(milliseconds: 5),
    confirmInterval: const Duration(milliseconds: 1),
    leaveConfirmTimeout: const Duration(milliseconds: 8),
    leavePollInterval: const Duration(milliseconds: 1),
    leaveRetryDelay: const Duration(milliseconds: 2),
    leaveAttempts: leaveAttempts,
    restoreWait: restoreWait,
    restorePollInterval: const Duration(milliseconds: 1),
    hotspotJournal: journal,
  );

  WifiHotspotSessionRecord record({
    String target = 'WiFi-1700000000',
    String ip = '192.168.4.1',
    WifiPreviousNetwork previous = const WifiPreviousNetwork.named('Home'),
    String phase = 'prepare',
  }) => WifiHotspotSessionRecord(
    targetSsid: target,
    deviceIp: ip,
    previous: previous,
    phase: phase,
    startedAt: DateTime.utc(2026, 12, 22, 10),
  );

  group('prepareSession S1/S2/S3 classification', () {
    test('S1 named, S2 unnamed and S3 not associated', () async {
      final cases = <(WifiNetworkStatus, WifiPreviousKind, String?)>[
        (_named('Home'), WifiPreviousKind.named, 'Home'),
        (_unnamed(), WifiPreviousKind.unnamed, null),
        (_notAssociated(), WifiPreviousKind.none, null),
      ];
      for (final entry in cases) {
        await journal.clear();
        final platform = _FakePlatform(entry.$1);
        final svc = service(platform);
        final result = await svc.prepareSession(
          targetSsid: 'WiFi-target',
          deviceIp: '192.168.4.1',
        );
        expect(result.admitted, isTrue, reason: entry.$2.name);
        expect(result.previous.kind, entry.$2);
        expect(result.previous.ssid, entry.$3);
        final load = await journal.load();
        expect(load.state, WifiHotspotJournalState.valid);
        expect(load.record!.targetSsid, 'WiFi-target');
        expect(load.record!.deviceIp, '192.168.4.1');
        expect(load.record!.previous.kind, entry.$2);
        expect(load.record!.phase, 'prepare');
      }
    });

    test('Wi-Fi off and unknown capability are not admitted', () async {
      final off = _FakePlatform(_off());
      final offResult = await service(off).prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      expect(offResult.admitted, isFalse);
      expect(offResult.previous.kind, WifiPreviousKind.none);
      expect(offResult.status.poweredOn, isFalse);

      final unknown = _FakePlatform(const WifiNetworkStatus.unknown());
      final unknownResult = await service(unknown).prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      expect(unknownResult.admitted, isFalse);
      expect(unknownResult.previous.kind, WifiPreviousKind.unknown);
    });

    test('a new prepare resets startedAt and overwrites the previous snapshot',
        () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-one',
        deviceIp: '192.168.4.1',
      );
      final first = (await journal.load()).record!.startedAt;
      await Future<void>.delayed(const Duration(milliseconds: 3));
      platform.status = _named('Cafe');
      await svc.prepareSession(
        targetSsid: 'WiFi-two',
        deviceIp: '192.168.4.2',
      );
      final second = (await journal.load()).record!;
      expect(second.startedAt.isAfter(first), isTrue);
      expect(second.targetSsid, 'WiFi-two');
      expect(second.deviceIp, '192.168.4.2');
      expect(second.previous.ssid, 'Cafe');
    });

    test('clearHotspotSession removes the journal without platform calls',
        () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-one',
        deviceIp: '192.168.4.1',
      );
      expect(await journalFile.exists(), isTrue);
      await svc.clearHotspotSession();
      expect(await journalFile.exists(), isFalse);
      expect(svc.previousSsid, isNull);
      expect(platform.events, isEmpty);
    });
  });

  group('leave (L)', () {
    test('retries disassociate, escalates attention, then clears via restore',
        () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform, leaveAttempts: 2);
      var onHotspot = false;
      var allow = false;
      platform.onDisassociate = () async {
        if (allow) {
          onHotspot = false;
          platform.status = _notAssociated();
          return const WifiDisassociateResult(ok: true, stillAssociated: false);
        }
        platform.status = _named('WiFi-target');
        onHotspot = true;
        return const WifiDisassociateResult(ok: true, stillAssociated: true);
      };
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      expect(
        await svc.joinHidden(ssid: 'WiFi-target', password: 'pw'),
        WifiJoinResult.joined,
      );
      onHotspot = true;

      expect(
        await svc.leave(isOnHotspot: () async => onHotspot),
        WifiLeaveResult.stillOnHotspot,
      );
      expect(platform.disassociateCalls, 2);
      var load = await journal.load();
      expect(load.state, WifiHotspotJournalState.valid);
      expect(load.record!.phase, 'attention');
      expect(load.record!.previous, const WifiPreviousNetwork.named('Home'));

      allow = true;
      expect(
        await svc.leave(isOnHotspot: () async => onHotspot),
        WifiLeaveResult.left,
      );
      expect(platform.disassociateCalls, 3);
      load = await journal.load();
      expect(load.record!.phase, 'leaving');

      expect(
        await svc.restorePrevious(isOnHotspot: () async => onHotspot),
        WifiRestoreResult.restored,
      );
      expect(platform.associates, ['Home']);
      expect(await journalFile.exists(), isFalse);
    });

    test('concurrent leave calls serialize so disassociate runs once', () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      final gate = Completer<void>();
      var onHotspot = true;
      platform.onDisassociate = () async {
        await gate.future;
        onHotspot = false;
        platform.status = _notAssociated();
        return const WifiDisassociateResult(ok: true, stillAssociated: false);
      };

      final first = svc.leave(isOnHotspot: () async => onHotspot);
      final second = svc.leave(isOnHotspot: () async => onHotspot);
      await _waitUntil(
        () => platform.disassociateCalls == 1,
        reason: 'first leave reached disassociate',
      );
      gate.complete();
      expect(await first, WifiLeaveResult.left);
      expect(await second, WifiLeaveResult.left);
      expect(platform.disassociateCalls, 1);
    });

    test('unnamed association with a false probe is left untouched', () async {
      final platform = _FakePlatform(_unnamed());
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      platform.status = _unnamed();

      expect(
        await svc.leave(isOnHotspot: () async => false),
        WifiLeaveResult.left,
      );
      expect(platform.disassociateCalls, 0);
      expect(platform.events, ['join']);
    });

    test('unnamed association with a true probe disassociates once', () async {
      final platform = _FakePlatform(_unnamed());
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      platform.status = _unnamed();
      var onHotspot = true;
      platform.onDisassociate = () async {
        onHotspot = false;
        platform.status = _notAssociated();
        return const WifiDisassociateResult(ok: true, stillAssociated: false);
      };

      expect(
        await svc.leave(isOnHotspot: () async => onHotspot),
        WifiLeaveResult.left,
      );
      expect(platform.disassociateCalls, 1);
    });

    test('a throwing probe is null/unknown and fails safe for unnamed', () async {
      final platform = _FakePlatform(_unnamed());
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      platform.status = _unnamed();

      expect(
        await svc.leave(
          isOnHotspot: () async => throw StateError('probe failed'),
        ),
        WifiLeaveResult.left,
      );
      expect(platform.disassociateCalls, 1);
    });

    test('unknown state fail-safe disassociates even when associated is false',
        () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      platform.status = const WifiNetworkStatus(
        supported: true,
        poweredOn: true,
        ssidState: WifiSsidState.unknown,
        associated: false,
        canDisassociate: true,
      );
      platform.onDisassociate = () async {
        platform.status = _notAssociated();
        return const WifiDisassociateResult(ok: true, stillAssociated: false);
      };

      expect(
        await svc.leave(
          isOnHotspot: () async => throw StateError('probe failed'),
        ),
        WifiLeaveResult.left,
      );
      expect(platform.disassociateCalls, 1);
    });
  });

  group('restore (R)', () {
    Future<WifiNetworkService> prepareAndJoin({
      required _FakePlatform platform,
      WifiNetworkStatus? initial,
      int leaveAttempts = 2,
      Duration restoreWait = const Duration(milliseconds: 12),
      WifiHotspotSessionJournalStore? overrideJournal,
      WifiNetworkService Function(_FakePlatform)? serviceFactory,
    }) async {
      platform.status = initial ?? _named('Home');
      final svc = serviceFactory?.call(platform) ??
          WifiNetworkService(
            platform: platform,
            capabilityTimeout: const Duration(milliseconds: 60),
            joinTimeout: const Duration(milliseconds: 60),
            restoreTimeout: const Duration(milliseconds: 60),
            confirmTimeout: const Duration(milliseconds: 5),
            confirmInterval: const Duration(milliseconds: 1),
            leaveConfirmTimeout: const Duration(milliseconds: 8),
            leavePollInterval: const Duration(milliseconds: 1),
            leaveRetryDelay: const Duration(milliseconds: 2),
            leaveAttempts: leaveAttempts,
            restoreWait: restoreWait,
            restorePollInterval: const Duration(milliseconds: 1),
            hotspotJournal: overrideJournal ?? journal,
          );
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      expect(
        await svc.joinHidden(ssid: 'WiFi-target', password: 'pw'),
        WifiJoinResult.joined,
      );
      return svc;
    }

    test('S1 auto-reconnect within the wait needs no explicit restore', () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = await prepareAndJoin(platform: platform);
      platform.status = _named('Home');

      expect(
        await svc.restorePrevious(isOnHotspot: () async => false),
        WifiRestoreResult.restored,
      );
      expect(platform.associates, isEmpty);
      expect(await journalFile.exists(), isFalse);
    });

    test('S1 explicit associateSaved after the wait restores the saved SSID',
        () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = await prepareAndJoin(platform: platform);
      platform.status = _notAssociated();

      expect(
        await svc.restorePrevious(isOnHotspot: () async => false),
        WifiRestoreResult.restored,
      );
      expect(platform.associates, ['Home']);
      expect(svc.previousSsid, isNull);
      expect(await journalFile.exists(), isFalse);
    });

    test('S1 explicit restore is still failed while the hotspot subnet holds',
        () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = await prepareAndJoin(platform: platform);
      platform.status = _notAssociated();
      // The platform claims Home, but the subnet probe still proves hotspot.
      var onHotspot = true;

      expect(
        await svc.restorePrevious(isOnHotspot: () async => onHotspot),
        WifiRestoreResult.failed,
      );
      expect(platform.associates, ['Home']);
      expect(svc.previousSsid, 'Home');
      expect(await journalFile.exists(), isTrue);
    });

    test('S2 restores when any non-hotspot association returns', () async {
      final platform = _FakePlatform(_unnamed());
      final svc = await prepareAndJoin(
        platform: platform,
        initial: _unnamed(),
      );
      platform.status = _unnamed();

      expect(
        await svc.restorePrevious(isOnHotspot: () async => false),
        WifiRestoreResult.restored,
      );
      expect(platform.associates, isEmpty);
      expect(await journalFile.exists(), isFalse);
    });

    test('S2 without an association after the wait fails and keeps the record',
        () async {
      final platform = _FakePlatform(_unnamed());
      final svc = await prepareAndJoin(
        platform: platform,
        initial: _unnamed(),
      );
      platform.status = _notAssociated();

      expect(
        await svc.restorePrevious(isOnHotspot: () async => false),
        WifiRestoreResult.failed,
      );
      expect(platform.associates, isEmpty);
      expect(await journalFile.exists(), isTrue);
    });

    test('S3 reports left once disassociated', () async {
      final platform = _FakePlatform(_notAssociated());
      final svc = await prepareAndJoin(
        platform: platform,
        initial: _notAssociated(),
      );
      platform.status = _notAssociated();

      expect(
        await svc.restorePrevious(isOnHotspot: () async => false),
        WifiRestoreResult.left,
      );
      expect(platform.associates, isEmpty);
      expect(await journalFile.exists(), isFalse);
    });

    test('a third network is never taken over and clears the record', () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = await prepareAndJoin(platform: platform);
      platform.status = _named('Cafe');

      expect(
        await svc.restorePrevious(isOnHotspot: () async => false),
        WifiRestoreResult.notOnDeviceHotspot,
      );
      expect(platform.associates, isEmpty);
      expect(svc.previousSsid, isNull);
    });

    test('unknown read state never clears the record or journal', () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = await prepareAndJoin(platform: platform);
      platform.status = const WifiNetworkStatus(
        supported: true,
        poweredOn: false,
        ssidState: WifiSsidState.unknown,
        associated: false,
        canDisassociate: true,
      );

      expect(
        await svc.restorePrevious(isOnHotspot: () async => false),
        WifiRestoreResult.ssidUnknown,
      );
      expect(svc.previousSsid, 'Home');
      expect(await journalFile.exists(), isTrue);
    });
  });

  group('startup recovery', () {
    test('missing journal does nothing', () async {
      final platform = _FakePlatform(_named('Work'));
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => true,
      );
      expect(result.outcome, WifiRecoveryOutcome.none);
      expect(platform.events, isEmpty);
    });

    test('corrupt journal issues exactly one fail-safe disassociate and clears',
        () async {
      await journalFile.writeAsString('{broken');
      final platform = _FakePlatform(_named('Work'));
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => true,
      );
      expect(result.outcome, WifiRecoveryOutcome.corruptDisconnected);
      expect(platform.disassociateCalls, 1);
      expect(await journalFile.exists(), isFalse);
    });

    test('corrupt journal with subnet false clears without disassociating',
        () async {
      await journalFile.writeAsString('{broken');
      final platform = _FakePlatform(_named('Work'));
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => false,
      );
      expect(result.outcome, WifiRecoveryOutcome.notOnHotspot);
      expect(platform.disassociateCalls, 0);
      expect(platform.events, isEmpty);
      expect(await journalFile.exists(), isFalse);
    });

    test('corrupt journal with an unavailable probe fails safe once',
        () async {
      await journalFile.writeAsString('{broken');
      final platform = _FakePlatform(_named('Work'));
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession();
      expect(result.outcome, WifiRecoveryOutcome.corruptDisconnected);
      expect(platform.disassociateCalls, 1);
      expect(await journalFile.exists(), isFalse);
    });

    test('restore landing on a third network maps recovery to left',
        () async {
      await journal.write(record(target: 'WiFi-target'));
      final platform = _FakePlatform(_named('WiFi-target'));
      var probe = true;
      platform.onDisassociate = () async {
        platform.status = _named('Cafe');
        probe = false;
        return const WifiDisassociateResult(ok: true, stillAssociated: false);
      };
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => probe,
      );
      expect(result.outcome, WifiRecoveryOutcome.left);
      expect(result.restoreResult, WifiRestoreResult.notOnDeviceHotspot);
      expect(platform.associateCalls, 0);
      expect(await journalFile.exists(), isFalse);
    });

    test('valid journal with subnet false makes no platform call and clears',
        () async {
      await journal.write(record(previous: const WifiPreviousNetwork.none()));
      final platform = _FakePlatform(_named('Work'));
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => false,
      );
      expect(result.outcome, WifiRecoveryOutcome.notOnHotspot);
      expect(platform.capabilityCalls, 0);
      expect(platform.events, isEmpty);
      expect(await journalFile.exists(), isFalse);
    });

    test('valid journal with unknown probe keeps the journal and calls nothing',
        () async {
      await journal.write(record());
      final platform = _FakePlatform(_named('Work'));
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => throw StateError('no probe'),
      );
      expect(result.outcome, WifiRecoveryOutcome.unknown);
      expect(platform.events, isEmpty);
      expect(await journalFile.exists(), isTrue);
    });

    test('valid journal with subnet true runs L then R once', () async {
      await journal.write(
        record(
          target: 'WiFi-target',
          previous: const WifiPreviousNetwork.named('Home'),
        ),
      );
      final platform = _FakePlatform(_named('WiFi-target'));
      var onHotspot = true;
      platform.onDisassociate = () async {
        onHotspot = false;
        platform.status = _notAssociated();
        return const WifiDisassociateResult(ok: true, stillAssociated: false);
      };
      final svc = service(platform);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => onHotspot,
      );
      expect(result.outcome, WifiRecoveryOutcome.restored);
      expect(platform.disassociateCalls, 1);
      expect(platform.associates, ['Home']);
      expect(platform.events, ['disassociate', 'associate:Home']);
      expect(await journalFile.exists(), isFalse);
    });

    test('a failed leave during recovery stops before R and keeps attention',
        () async {
      await journal.write(record(target: 'WiFi-target'));
      final platform = _FakePlatform(_named('WiFi-target'));
      platform.onDisassociate = () async =>
          const WifiDisassociateResult(ok: true, stillAssociated: true);
      final svc = service(platform, leaveAttempts: 2);
      final result = await svc.recoverInterruptedSession(
        isOnHotspot: () async => true,
      );
      expect(result.outcome, WifiRecoveryOutcome.attention);
      expect(result.leaveResult, WifiLeaveResult.stillOnHotspot);
      expect(platform.disassociateCalls, 2);
      expect(platform.associateCalls, 0);
      final load = await journal.load();
      expect(load.state, WifiHotspotJournalState.valid);
      expect(load.record!.phase, 'attention');
    });
  });

  group('shutdown hook', () {
    test('disassociates from the target hotspot and keeps the journal',
        () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      expect(await journalFile.exists(), isTrue);

      await svc.disassociateForShutdown();

      expect(platform.disassociateCalls, 1);
      expect(await journalFile.exists(), isTrue);
    });

    test('leaves a third network alone', () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      platform.status = _named('Cafe');

      await svc.disassociateForShutdown();

      expect(platform.disassociateCalls, 0);
    });

    test('handles unknown ssid state while associated as fail-safe', () async {
      final platform = _FakePlatform(_named('Home'));
      final svc = service(platform);
      await svc.prepareSession(
        targetSsid: 'WiFi-target',
        deviceIp: '192.168.4.1',
      );
      await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
      platform.status = const WifiNetworkStatus(
        supported: true,
        poweredOn: true,
        ssidState: WifiSsidState.unknown,
        associated: false,
        canDisassociate: true,
      );
      // Explicit associated=true with unknown ssid is malformed, so use the
      // constructor directly: the shutdown hook must still disassociate.
      platform.status = const WifiNetworkStatus(
        supported: true,
        poweredOn: true,
        ssidState: WifiSsidState.unknown,
        associated: true,
        canDisassociate: true,
      );

      await svc.disassociateForShutdown();

      expect(platform.disassociateCalls, 1);
    });

    test('unnamed shutdown consults the subnet probe and only disconnects when true',
        () async {
      for (final probe in const <bool?>[false, null, true]) {
        await journal.clear();
        final platform = _FakePlatform(_unnamed());
        final svc = service(platform);
        await svc.prepareSession(
          targetSsid: 'WiFi-target',
          deviceIp: '192.168.4.1',
        );
        await svc.joinHidden(ssid: 'WiFi-target', password: 'pw');
        platform.status = _unnamed();

        await svc.disassociateForShutdown(
          isOnHotspot: probe == null
              ? () async => throw StateError('probe failed')
              : () async => probe,
        );

        expect(
          platform.disassociateCalls,
          probe == true ? 1 : 0,
          reason: 'probe=$probe',
        );
      }
    });
  });
}
