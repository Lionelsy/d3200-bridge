// Adversarial cases for the Wi-Fi capability service.
//
// `wifi_network_service_test.dart` covers each row of the restore table and the
// admission rules once. This file attacks the timing-sensitive part: several
// restores running while a join is still landing, a join whose capability read
// timed out, a switch-back that times out and is retried, two concurrent
// restores behind a slow switch, a restore that must re-read the network when
// its turn comes instead of reusing a queued snapshot, platform failures that
// are not `Exception`s, platform-shaped maps with object keys, and credential
// limits measured in bytes rather than characters.
//
// Nothing here runs a real association: every call goes through an injected
// platform fake or the test binary messenger.

import 'dart:async';

import 'package:anker_recorder/platform/wifi_network_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelWifiNetworkPlatform.channelName,
);

WifiNetworkStatus _status({
  bool supported = true,
  bool poweredOn = true,
  WifiSsidState state = WifiSsidState.known,
  String? ssid = 'Home',
}) => WifiNetworkStatus(
  supported: supported,
  poweredOn: poweredOn,
  ssidState: state,
  ssid: ssid,
);

/// Injected platform with mutable status, recorded calls and one gate per
/// method so a call can be held in flight without waiting for a real timeout.
class _FakePlatform implements WifiNetworkPlatform {
  _FakePlatform(this.status);

  WifiNetworkStatus status;
  Object? capabilityError;
  Completer<WifiNetworkStatus>? capabilityGate;
  int capabilityCalls = 0;

  WifiJoinResult joinResult = WifiJoinResult.joined;
  Object? joinError;
  Completer<WifiJoinResult>? joinGate;
  final List<List<String>> joins = <List<String>>[];

  bool associateResult = true;
  Object? associateError;
  Completer<bool>? associateGate;
  final List<String> associates = <String>[];

  @override
  Future<WifiNetworkStatus> capability() {
    capabilityCalls++;
    final error = capabilityError;
    if (error != null) throw error;
    final gate = capabilityGate;
    if (gate != null) return gate.future;
    return Future<WifiNetworkStatus>.value(status);
  }

  @override
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  }) {
    joins.add(<String>[ssid, password]);
    final error = joinError;
    if (error != null) throw error;
    final gate = joinGate;
    if (gate != null) return gate.future;
    return Future<WifiJoinResult>.value(joinResult);
  }

  @override
  Future<bool> associateSaved({required String ssid}) {
    associates.add(ssid);
    final error = associateError;
    if (error != null) throw error;
    final gate = associateGate;
    if (gate != null) return gate.future;
    if (associateResult) {
      status = WifiNetworkStatus(
        supported: true,
        poweredOn: true,
        ssidState: WifiSsidState.known,
        ssid: ssid,
        canDisassociate: true,
      );
    }
    return Future<bool>.value(associateResult);
  }

  bool disassociateResult = true;
  bool disassociateStillAssociated = false;
  Object? disassociateError;
  Completer<WifiDisassociateResult>? disassociateGate;
  int disassociateCalls = 0;

  @override
  Future<WifiDisassociateResult> disassociate() {
    disassociateCalls++;
    final error = disassociateError;
    if (error != null) throw error;
    final gate = disassociateGate;
    if (gate != null) return gate.future;
    final result = WifiDisassociateResult(
      ok: disassociateResult,
      stillAssociated: disassociateStillAssociated,
    );
    if (disassociateResult && !disassociateStillAssociated) {
      status = WifiNetworkStatus(
        supported: true,
        poweredOn: true,
        ssidState: WifiSsidState.notAssociated,
        canDisassociate: true,
      );
    }
    return Future<WifiDisassociateResult>.value(result);
  }
}

WifiNetworkService _service(
  _FakePlatform platform, {
  Duration capability = const Duration(milliseconds: 40),
  Duration join = const Duration(milliseconds: 40),
  Duration restore = const Duration(milliseconds: 40),
}) => WifiNetworkService(
  platform: platform,
  capabilityTimeout: capability,
  joinTimeout: join,
  restoreTimeout: restore,
  confirmTimeout: const Duration(milliseconds: 20),
  confirmInterval: const Duration(milliseconds: 4),
  leaveConfirmTimeout: const Duration(milliseconds: 20),
  leavePollInterval: const Duration(milliseconds: 4),
  leaveRetryDelay: const Duration(milliseconds: 4),
  leaveAttempts: 4,
  restoreWait: Duration.zero,
  restorePollInterval: const Duration(milliseconds: 4),
);

/// Lets pending microtasks and timers run.
Future<void> _settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Polls [condition] until it holds, so a missing platform call fails with a
/// clear message instead of a timeout in an unrelated assertion.
Future<void> _until(bool Function() condition, String description) async {
  for (var i = 0; i < 400; i++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('timed out waiting for $description');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('in-flight join guard across queued restores', () {
    test('several restores during a stuck join keep the record until it lands',
        () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        join: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'the wait timed out but the platform call is still flying',
      );
      expect(service.previousSsid, 'Home');

      final results = await Future.wait(<Future<WifiRestoreResult>>[
        service.restorePrevious(),
        service.restorePrevious(),
        service.restorePrevious(),
      ]);
      expect(results, everyElement(WifiRestoreResult.restored));
      expect(
        service.previousSsid,
        'Home',
        reason: 'no restore may clear the record while the join can still land',
      );
      expect(platform.associates, isEmpty);

      expect(
        await service.joinHidden(ssid: 'Cafe', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'the in-flight slot is still held',
      );
      expect(platform.joins, hasLength(1));

      platform.status = _status(ssid: 'Work');
      gate.complete(WifiJoinResult.joined);
      await _settle();

      // The late joined landing restored automatically during _settle() and cleared the record.
      expect(await service.restorePrevious(), WifiRestoreResult.noPreviousNetwork);
      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);
    });

    test('the guard is released when the stuck join fails in the background',
        () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        join: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(service.previousSsid, 'Home');

      gate.completeError(StateError('association dropped'));
      await _settle();

      expect(
        await service.restorePrevious(),
        WifiRestoreResult.restored,
        reason: 'the Mac is still on the old network, now with no join pending',
      );
      expect(service.previousSsid, isNull);
      expect(platform.associates, isEmpty);
    });

    test('a join whose capability read timed out never records a network',
        () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      platform.capabilityGate = Completer<WifiNetworkStatus>();
      final service = _service(
        platform,
        capability: const Duration(milliseconds: 10),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(platform.joins, isEmpty);
      expect(service.previousSsid, isNull);

      // The abandoned capability read finishes later with a usable answer; it
      // must not leave a record or a pending join behind.
      platform.capabilityGate!.complete(_status(ssid: 'Work'));
      platform.capabilityGate = null;
      await _settle();

      expect(service.previousSsid, isNull);
      expect(
        await service.restorePrevious(),
        WifiRestoreResult.noPreviousNetwork,
      );
      expect(platform.associates, isEmpty);

      platform.status = _status(ssid: 'Home');
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(service.previousSsid, 'Home');
    });

    test('a third network during a stuck join does not drop the record',
        () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        join: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      platform.status = _status(ssid: 'Cafe');

      expect(
        await service.restorePrevious(),
        WifiRestoreResult.notOnDeviceHotspot,
        reason: 'the Mac is on a third network, so nothing is switched',
      );
      expect(
        service.previousSsid,
        'Home',
        reason: 'the pending join could still move the Mac off that network',
      );

      gate.complete(WifiJoinResult.joined);
      await _settle();

      // The late joined landing's automatic restore settled on the third network and cleared the record.
      expect(await service.restorePrevious(), WifiRestoreResult.noPreviousNetwork);
      expect(
        service.previousSsid,
        isNull,
        reason: 'with nothing in flight the third network clears the record',
      );
      expect(platform.associates, isEmpty);
    });
  });

  group('restore serialisation and re-evaluation', () {
    test('concurrent restores switch back once when the switch is slow',
        () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      platform.status = _status(ssid: 'Work');
      platform.associateGate = Completer<bool>();

      final first = service.restorePrevious();
      final second = service.restorePrevious();
      await _until(
        () => platform.associates.isNotEmpty,
        'the first switch-back',
      );

      // The saved profile reconnects the old network while the second restore
      // is still queued.
      platform.status = _status(ssid: 'Home');
      platform.associateGate!.complete(true);
      platform.associateGate = null;

      expect(await first, WifiRestoreResult.restored);
      expect(await second, WifiRestoreResult.noPreviousNetwork);
      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);
    });

    test('a restore queued before the network changed re-reads it at its turn',
        () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      platform.status = _status(ssid: 'Work');
      platform.associateGate = Completer<bool>();

      final first = service.restorePrevious();
      await _until(
        () => platform.associates.isNotEmpty,
        'the first switch-back',
      );

      // The user joins another network while the first switch-back is still in
      // flight; a restore that reused the queued snapshot would grab the Mac
      // back from it.
      platform.status = _status(ssid: 'Cafe');
      final second = service.restorePrevious();

      platform.associateGate!.complete(false);
      platform.associateGate = null;

      expect(await first, WifiRestoreResult.failed);
      expect(await second, WifiRestoreResult.notOnDeviceHotspot);
      expect(platform.associates, hasLength(1));
      expect(service.previousSsid, isNull);
    });

    test('a timed-out switch-back is retried by the next restore', () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      final service = _service(
        platform,
        restore: const Duration(milliseconds: 10),
      );
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      platform.status = _status(ssid: 'Work');
      platform.associateGate = Completer<bool>();

      expect(await service.restorePrevious(), WifiRestoreResult.failed);
      expect(service.previousSsid, 'Home');

      platform.associateGate = null;
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(platform.associates, <String>['Home', 'Home']);
      expect(service.previousSsid, isNull);
    });

    test('the capability query keeps answering while a join is stuck', () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      platform.joinGate = Completer<WifiJoinResult>();
      final service = _service(
        platform,
        join: const Duration(milliseconds: 10),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(await service.canAutoJoin, isTrue);
      expect(service.previousSsid, 'Home');
    });
  });

  group('hostile platform failures', () {
    test('throws that are not Exceptions are swallowed everywhere', () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      platform.capabilityError = 'boom';
      final service = _service(platform);

      expect(await service.canAutoJoin, isFalse);
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'an unprovable capability must never start an association',
      );
      expect(platform.joins, isEmpty);

      platform.capabilityError = null;
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(service.previousSsid, 'Home');

      platform.capabilityError = 42;
      expect(
        await service.restorePrevious(),
        WifiRestoreResult.ssidUnknown,
      );
      expect(service.previousSsid, 'Home');

      platform.capabilityError = null;
      platform.status = _status(ssid: 'Work');
      platform.associateError = 'switch exploded';
      expect(await service.restorePrevious(), WifiRestoreResult.failed);
      expect(service.previousSsid, 'Home');

      platform.associateError = null;
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(service.previousSsid, isNull);
    });
  });

  group('platform payload shapes', () {
    test('a platform-shaped map with object keys is understood', () {
      final Map<Object?, Object?> raw = <Object?, Object?>{};
      raw['supported'] = true;
      raw['poweredOn'] = true;
      raw['ssidState'] = 'known';
      raw['ssid'] = 'Work';
      raw[7] = 'ignored';

      final status = WifiNetworkStatus.fromChannel(raw);

      expect(status.supported, isTrue);
      expect(status.poweredOn, isTrue);
      expect(status.ssidState, WifiSsidState.known);
      expect(status.ssid, 'Work');
      expect(status.hasKnownSsid, isTrue);
    });

    test('a hostile dictionary degrades without throwing', () {
      final status = WifiNetworkStatus.fromChannel(<Object?, Object?>{
        'supported': <String>[],
        'poweredOn': 'true',
        'ssidState': 3,
        'ssid': 9,
      });

      expect(status.supported, isFalse);
      expect(status.poweredOn, isFalse);
      expect(
        status.ssidState,
        WifiSsidState.unknown,
        reason: 'an unreadable payload cannot prove an association',
      );
      expect(status.ssid, isNull);
      expect(status.hasKnownSsid, isFalse);
    });

    test('the channel adapter decodes an object-keyed dictionary', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            expect(call.method, 'capability');
            final Map<Object?, Object?> payload = <Object?, Object?>{};
            payload['supported'] = true;
            payload['poweredOn'] = true;
            payload['ssidState'] = 'notAssociated';
            payload[0] = 'extra';
            return payload;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_channel, null);
      });

      const platform = MethodChannelWifiNetworkPlatform();
      final status = await platform.capability();

      expect(status.supported, isTrue);
      expect(status.poweredOn, isTrue);
      expect(status.ssidState, WifiSsidState.notAssociated);
      expect(status.ssid, isNull);
    });
  });

  group('credential byte limits', () {
    test('limits are measured in UTF-8 bytes, not characters', () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      final service = _service(platform);

      final ssidAtLimit = 'a' * 30 + 'é'; // 32 bytes, 31 scalars
      final ssidOverLimit = 'a' * 31 + 'é'; // 33 bytes, 32 scalars
      final passwordAtLimit = 'p' * 61 + 'é'; // 63 bytes
      final passwordOverLimit = 'p' * 62 + 'é'; // 64 bytes

      expect(ssidAtLimit.length, 31);
      expect(ssidOverLimit.length, 32);

      expect(
        await service.joinHidden(
          ssid: ssidAtLimit,
          password: passwordAtLimit,
        ),
        WifiJoinResult.joined,
      );
      expect(
        await service.joinHidden(ssid: ssidOverLimit, password: 'pw'),
        WifiJoinResult.failed,
        reason: '33 bytes is over the limit even though it is 32 characters',
      );
      expect(
        await service.joinHidden(ssid: 'Work', password: passwordOverLimit),
        WifiJoinResult.failed,
      );

      expect(platform.joins, <List<String>>[
        <String>[ssidAtLimit, passwordAtLimit],
      ]);
      expect(
        service.previousSsid,
        'Home',
        reason: 'a rejected attempt never rewrites the recorded network',
      );
    });

    test('a second join in flight never rewrites the recorded network',
        () async {
      final platform = _FakePlatform(_status(ssid: 'Home'));
      platform.joinGate = Completer<WifiJoinResult>();
      final service = _service(
        platform,
        join: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(
        await service.joinHidden(ssid: 'Cafe', password: 'pw'),
        WifiJoinResult.failed,
      );

      expect(platform.joins, <List<String>>[
        <String>['Work', 'pw'],
      ]);
      expect(service.previousSsid, 'Home');
    });
  });
}
