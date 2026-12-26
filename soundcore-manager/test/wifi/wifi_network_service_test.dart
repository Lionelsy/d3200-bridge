// Contract for the Wi-Fi capability service: status parsing, the capability
// gate, the join admission rules, the restore table and the in-flight join
// guard that keeps a late landing reversible.
//
// The native side (`soundcore/wifi`, `networksetup` argv and output parsing) is
// covered by `macos/RunnerTests/WifiNetworkCommandTests.swift`. These tests
// never run a real association: every call goes through an injected platform
// fake or the test binary messenger.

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
  bool? canDisassociate,
  bool adminRequiredForAssociation = false,
}) => WifiNetworkStatus(
  supported: supported,
  poweredOn: poweredOn,
  ssidState: state,
  ssid: ssid,
  canDisassociate: canDisassociate,
  adminRequiredForAssociation: adminRequiredForAssociation,
);

/// Injected platform: mutable current status, recorded calls and one gate per
/// call so the tests can hold a call in flight without waiting for a timeout.
class _FakeWifiPlatform implements WifiNetworkPlatform {
  _FakeWifiPlatform(this.status);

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
  _FakeWifiPlatform platform, {
  Duration capabilityTimeout = const Duration(milliseconds: 40),
  Duration joinTimeout = const Duration(milliseconds: 40),
  Duration restoreTimeout = const Duration(milliseconds: 40),
}) => WifiNetworkService(
  platform: platform,
  capabilityTimeout: capabilityTimeout,
  joinTimeout: joinTimeout,
  restoreTimeout: restoreTimeout,
  confirmTimeout: const Duration(milliseconds: 20),
  confirmInterval: const Duration(milliseconds: 4),
  leaveConfirmTimeout: const Duration(milliseconds: 20),
  leavePollInterval: const Duration(milliseconds: 4),
  leaveRetryDelay: const Duration(milliseconds: 4),
  leaveAttempts: 4,
  restoreWait: Duration.zero,
  restorePollInterval: const Duration(milliseconds: 4),
);

/// Lets queued microtasks and zero-delay callbacks run without real waits.
Future<void> _settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Polls [condition] until it holds, so a missing automatic restore fails with
/// a clear message instead of a confusing assertion on a later field.
Future<void> _until(bool Function() condition, String description) async {
  for (var i = 0; i < 400; i++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('timed out waiting for $description');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('status parsing', () {
    test('a non-map payload is fully unknown', () {
      for (final raw in <Object?>[null, 'x', 3, <Object?>[true]]) {
        final status = WifiNetworkStatus.fromChannel(raw);
        expect(status.supported, isFalse);
        expect(status.poweredOn, isFalse);
        expect(status.ssidState, WifiSsidState.unknown);
        expect(status.ssid, isNull);
        expect(status.hasKnownSsid, isFalse);
      }
    });

    test('an explicit state is parsed with its SSID', () {
      final known = WifiNetworkStatus.fromChannel(const {
        'supported': true,
        'poweredOn': true,
        'ssidState': 'known',
        'ssid': 'Work',
      });
      expect(known.supported, isTrue);
      expect(known.poweredOn, isTrue);
      expect(known.ssidState, WifiSsidState.known);
      expect(known.ssid, 'Work');
      expect(known.hasKnownSsid, isTrue);

      final notAssociated = WifiNetworkStatus.fromChannel(const {
        'supported': true,
        'poweredOn': true,
        'ssidState': 'notAssociated',
      });
      expect(notAssociated.ssidState, WifiSsidState.notAssociated);
      expect(notAssociated.ssid, isNull);

      final unknown = WifiNetworkStatus.fromChannel(const {
        'supported': true,
        'poweredOn': true,
        'ssidState': 'unknown',
      });
      expect(unknown.ssidState, WifiSsidState.unknown);
    });

    test('a missing state falls back to the SSID field', () {
      final withSsid = WifiNetworkStatus.fromChannel(const {
        'supported': true,
        'poweredOn': true,
        'ssid': 'Work',
      });
      expect(withSsid.ssidState, WifiSsidState.known);
      expect(withSsid.ssid, 'Work');

      final withoutSsid = WifiNetworkStatus.fromChannel(const {
        'supported': true,
        'poweredOn': true,
      });
      expect(withoutSsid.ssidState, WifiSsidState.unknown);
    });

    test('a known state without a usable SSID degrades to unknown', () {
      for (final raw in const <Object?>[null, '', 42, <String>[]]) {
        final status = WifiNetworkStatus.fromChannel(<String, Object?>{
          'supported': true,
          'poweredOn': true,
          'ssidState': 'known',
          'ssid': raw,
        });
        expect(
          status.ssidState,
          WifiSsidState.unknown,
          reason: 'known with ssid=$raw cannot be proven',
        );
        expect(status.ssid, isNull);
      }
    });

    test('a non-known state ignores a leftover SSID', () {
      final status = WifiNetworkStatus.fromChannel(const {
        'supported': true,
        'poweredOn': true,
        'ssidState': 'notAssociated',
        'ssid': 'Work',
      });
      expect(status.ssidState, WifiSsidState.notAssociated);
      expect(status.ssid, isNull);
    });

    test('capability flags only accept a real true', () {
      final status = WifiNetworkStatus.fromChannel(const {
        'supported': 1,
        'poweredOn': 'true',
        'ssidState': 'unknown',
      });
      expect(status.supported, isFalse);
      expect(status.poweredOn, isFalse);

      final minimal = WifiNetworkStatus.fromChannel(const <String, Object?>{});
      expect(minimal.supported, isFalse);
      expect(minimal.poweredOn, isFalse);
      expect(minimal.ssidState, WifiSsidState.unknown);
    });

    test('hasKnownSsid requires a known non-empty SSID', () {
      expect(_status(ssid: 'Work').hasKnownSsid, isTrue);
      expect(_status(ssid: null).hasKnownSsid, isFalse);
      expect(_status(ssid: '').hasKnownSsid, isFalse);
      expect(
        _status(state: WifiSsidState.notAssociated, ssid: 'Work').hasKnownSsid,
        isFalse,
      );
    });

    test('v2 channel table covers every state, explicit flag and malformed field', () {
      final cases = <({
        String name,
        Map<String, Object?> raw,
        bool supported,
        bool poweredOn,
        WifiSsidState state,
        String? ssid,
        bool associated,
        bool canDisassociate,
        String? interfaceName,
        bool adminRequired,
        String backend,
      })>[
        (
          name: 'full known corewlan payload',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 'known',
            'ssid': ' Work ',
            'associated': true,
            'canDisassociate': true,
            'interfaceName': ' en0 ',
            'adminRequiredForAssociation': true,
            'backend': 'corewlan',
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.known,
          ssid: 'Work',
          associated: true,
          canDisassociate: true,
          interfaceName: 'en0',
          adminRequired: true,
          backend: 'corewlan',
        ),
        (
          name: 'unnamed associated defaults associated=true and backend=none',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 'unnamed',
            'canDisassociate': true,
            'backend': 'bogus',
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.unnamed,
          ssid: null,
          associated: true,
          canDisassociate: true,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
        (
          name: 'unnamed with explicit associated=false is unknown',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 'unnamed',
            'associated': false,
            'canDisassociate': true,
            'backend': 'networksetup',
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.unknown,
          ssid: null,
          associated: false,
          canDisassociate: true,
          interfaceName: null,
          adminRequired: false,
          backend: 'networksetup',
        ),
        (
          name: 'notAssociated explicit false stays notAssociated',
          raw: const {
            'supported': true,
            'poweredOn': false,
            'ssidState': 'notAssociated',
            'associated': false,
            'canDisassociate': false,
            'interfaceName': '   ',
            'adminRequiredForAssociation': false,
            'backend': 'corewlan',
          },
          supported: true,
          poweredOn: false,
          state: WifiSsidState.notAssociated,
          ssid: null,
          associated: false,
          canDisassociate: false,
          interfaceName: null,
          adminRequired: false,
          backend: 'corewlan',
        ),
        (
          name: 'notAssociated contradictory associated=true is unknown',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 'notAssociated',
            'associated': true,
            'canDisassociate': true,
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.unknown,
          ssid: null,
          associated: false,
          canDisassociate: true,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
        (
          name: 'known malformed associated degrades to unknown',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 'known',
            'ssid': 'Work',
            'associated': 'yes',
            'canDisassociate': true,
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.unknown,
          ssid: null,
          associated: false,
          canDisassociate: true,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
        (
          name: 'unknown state drops leftover ssid and malformed flags',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 'unknown',
            'ssid': 'Work',
            'associated': true,
            'canDisassociate': 'yes',
            'adminRequiredForAssociation': 1,
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.unknown,
          ssid: null,
          associated: false,
          canDisassociate: false,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
        (
          name: 'present but malformed ssidState degrades to unknown',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 7,
            'ssid': 'Work',
            'canDisassociate': true,
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.unknown,
          ssid: null,
          associated: false,
          canDisassociate: true,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
        (
          name: 'legacy payload with trimmed ssid proves known',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssid': ' Work ',
            'canDisassociate': true,
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.known,
          ssid: 'Work',
          associated: true,
          canDisassociate: true,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
        (
          name: 'legacy payload with blank ssid is unknown',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssid': '   ',
            'canDisassociate': true,
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.unknown,
          ssid: null,
          associated: false,
          canDisassociate: true,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
        (
          name: 'missing canDisassociate defaults false',
          raw: const {
            'supported': true,
            'poweredOn': true,
            'ssidState': 'known',
            'ssid': 'Work',
          },
          supported: true,
          poweredOn: true,
          state: WifiSsidState.known,
          ssid: 'Work',
          associated: true,
          canDisassociate: false,
          interfaceName: null,
          adminRequired: false,
          backend: 'none',
        ),
      ];

      for (final c in cases) {
        final s = WifiNetworkStatus.fromChannel(c.raw);
        expect(s.supported, c.supported, reason: c.name);
        expect(s.poweredOn, c.poweredOn, reason: c.name);
        expect(s.ssidState, c.state, reason: c.name);
        expect(s.ssid, c.ssid, reason: c.name);
        expect(s.associated, c.associated, reason: c.name);
        expect(s.canDisassociate, c.canDisassociate, reason: c.name);
        expect(s.interfaceName, c.interfaceName, reason: c.name);
        expect(
          s.adminRequiredForAssociation,
          c.adminRequired,
          reason: c.name,
        );
        expect(s.backend, c.backend, reason: c.name);
      }
    });
  });

  group('capability gate', () {
    test('a known or notAssociated network can auto-join', () async {
      final known = _FakeWifiPlatform(_status(ssid: 'Home'));
      expect(await _service(known).canAutoJoin, isTrue);

      final notAssociated = _FakeWifiPlatform(
        _status(state: WifiSsidState.notAssociated, ssid: null),
      );
      expect(await _service(notAssociated).canAutoJoin, isTrue);
    });

    test('unknown, unsupported and powered-off states cannot auto-join', () async {
      expect(
        await _service(
          _FakeWifiPlatform(_status(state: WifiSsidState.unknown, ssid: null)),
        ).canAutoJoin,
        isFalse,
      );
      expect(
        await _service(_FakeWifiPlatform(_status(supported: false))).canAutoJoin,
        isFalse,
      );
      expect(
        await _service(_FakeWifiPlatform(_status(poweredOn: false))).canAutoJoin,
        isFalse,
      );
    });

    test('a missing disassociate primitive blocks auto-join', () async {
      final platform = _FakeWifiPlatform(
        _status(ssid: 'Home', canDisassociate: false),
      );
      final service = _service(platform);
      expect(await service.canAutoJoin, isFalse);
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.notCapable,
      );
      expect(platform.joins, isEmpty);
      expect(platform.capabilityCalls, 2);
    });

    test('every read asks the platform again', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);

      expect(await service.canAutoJoin, isTrue);
      platform.status = _status(state: WifiSsidState.unknown, ssid: null);
      expect(await service.canAutoJoin, isFalse);
      expect(platform.capabilityCalls, 2);
      expect(platform.joins, isEmpty, reason: 'a capability read never joins');
    });

    test('a platform failure or timeout is false', () async {
      final failing = _FakeWifiPlatform(_status());
      failing.capabilityError = PlatformException(code: 'boom');
      expect(await _service(failing).canAutoJoin, isFalse);

      final timedOut = _FakeWifiPlatform(_status());
      timedOut.capabilityGate = Completer<WifiNetworkStatus>();
      expect(
        await _service(
          timedOut,
          capabilityTimeout: const Duration(milliseconds: 10),
        ).canAutoJoin,
        isFalse,
      );
    });
  });

  group('joinHidden admission', () {
    test('a successful join records the network it replaced', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);

      expect(service.previousSsid, isNull);
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(platform.joins, <List<String>>[
        <String>['Work', 'pw'],
      ]);
      expect(service.previousSsid, 'Home');
    });

    test('joining the current network does not call the platform', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);

      expect(await service.joinHidden(ssid: 'Home', password: 'x'), WifiJoinResult.joined);
      expect(platform.joins, isEmpty);
      expect(service.previousSsid, isNull);
    });

    test('joining the current network keeps an existing record', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(ssid: 'Work');
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);
      expect(platform.joins, hasLength(1));
      expect(service.previousSsid, 'Home');
    });

    test('a new association replaces the recorded network', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(ssid: 'Work');
      expect(await service.joinHidden(ssid: 'Cafe', password: 'pw'), WifiJoinResult.joined);
      expect(service.previousSsid, 'Work');
    });

    test('notAssociated is admitted as S3 when disassociation is available',
        () async {
      final platform = _FakeWifiPlatform(
        _status(state: WifiSsidState.notAssociated, ssid: null),
      );
      final service = _service(platform);

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(platform.joins, hasLength(1));
      expect(service.previousNetwork?.kind, WifiPreviousKind.none);
    });

    test('unnamed (withheld SSID) is admitted as S2', () async {
      final platform = _FakeWifiPlatform(
        _status(state: WifiSsidState.unnamed, ssid: null),
      );
      final service = _service(platform);

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(platform.joins, hasLength(1));
      expect(service.previousNetwork?.kind, WifiPreviousKind.unnamed);
    });

    test('an unknown current network is fail-closed', () async {
      final platform = _FakeWifiPlatform(
        _status(state: WifiSsidState.unknown, ssid: null),
      );

      expect(
        await _service(platform).joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(platform.joins, isEmpty);

      final unknownPoweredOff = _FakeWifiPlatform(
        _status(
          state: WifiSsidState.unknown,
          ssid: null,
          poweredOn: false,
        ),
      );
      expect(
        await _service(
          unknownPoweredOff,
        ).joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'unknown is checked before poweredOn: a read error is not off',
      );
      expect(unknownPoweredOff.joins, isEmpty);
    });

    test('an unsupported adapter is not capable and Wi-Fi off reports wifiOff',
        () async {
      final unsupported = _FakeWifiPlatform(_status(supported: false));
      expect(
        await _service(unsupported).joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.notCapable,
      );
      expect(unsupported.joins, isEmpty);

      final off = _FakeWifiPlatform(_status(poweredOn: false));
      expect(
        await _service(off).joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.wifiOff,
      );
      expect(off.joins, isEmpty);
    });

    test('admin-required association is refused before the platform call', () async {
      final platform = _FakeWifiPlatform(
        _status(ssid: 'Home', adminRequiredForAssociation: true),
      );
      final service = _service(platform);

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.adminRequired,
      );
      expect(platform.joins, isEmpty);
      expect(service.previousSsid, isNull);
    });

    test('invalid credentials fail without calling the platform', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);

      final invalid = <List<String>>[
        <String>['', 'pw'],
        <String>['a' * 33, 'pw'],
        <String>['a\nb', 'pw'],
        <String>['Work', 'p' * 64],
        <String>['Work', 'p\u0001'],
      ];
      for (final credentials in invalid) {
        expect(
          await service.joinHidden(
            ssid: credentials[0],
            password: credentials[1],
          ),
          WifiJoinResult.failed,
          reason: 'credentials ${credentials[0].length}/'
              '${credentials[1].length} must be rejected',
        );
      }
      expect(platform.joins, isEmpty);
      expect(service.previousSsid, isNull);
    });

    test('the byte limits accept the boundary values', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);

      expect(
        await service.joinHidden(ssid: 'a' * 32, password: 'p' * 63),
        WifiJoinResult.joined,
      );
      expect(
        await service.joinHidden(ssid: '😀' * 8, password: ''),
        WifiJoinResult.joined,
        reason: 'eight four-byte scalars are exactly 32 bytes; empty password '
            'is allowed',
      );
      expect(platform.joins, <List<String>>[
        <String>['a' * 32, 'p' * 63],
        <String>['😀' * 8, ''],
      ]);
    });

    test('a second join while one is in flight fails fast', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(platform, joinTimeout: const Duration(milliseconds: 20));

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'the wait timed out but the platform call is still flying',
      );
      expect(
        await service.joinHidden(ssid: 'Other', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'a join in flight must not be queued behind',
      );
      expect(platform.joins, hasLength(1));

      gate.complete(WifiJoinResult.joined);
      await pumpEventQueue();
      platform.joinGate = null;
      expect(
        await service.joinHidden(ssid: 'Other', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(platform.joins, hasLength(2));
    });

    test('a synchronous platform error fails the join', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      platform.joinError = StateError('no permission');
      final service = _service(platform);

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(service.previousSsid, 'Home');

      platform.joinError = null;
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
        reason: 'a synchronous throw must not latch the in-flight slot',
      );
    });

    test('an asynchronous platform error fails and resets the in-flight slot', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(platform);

      final pending = service.joinHidden(ssid: 'Work', password: 'pw');
      gate.completeError(StateError('association dropped'));
      expect(await pending, WifiJoinResult.failed);

      platform.joinGate = null;
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
        reason: 'the in-flight slot is released when the platform future ends',
      );
    });

    test('the platform result is passed through', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);

      platform.joinResult = WifiJoinResult.permissionDenied;
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.permissionDenied,
      );

      platform.joinResult = WifiJoinResult.notCapable;
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.notCapable,
      );
    });

    test('a capability failure or timeout fails before the platform is called', () async {
      final failing = _FakeWifiPlatform(_status(ssid: 'Home'));
      failing.capabilityError = PlatformException(code: 'boom');
      expect(
        await _service(failing).joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'an unprovable capability must never start an association',
      );
      expect(failing.joins, isEmpty);

      final timedOut = _FakeWifiPlatform(_status(ssid: 'Home'));
      timedOut.capabilityGate = Completer<WifiNetworkStatus>();
      expect(
        await _service(
          timedOut,
          capabilityTimeout: const Duration(milliseconds: 10),
        ).joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(timedOut.joins, isEmpty);
    });
  });

  group('prepareSession unknown state', () {
    test('keeps previous unknown even when poweredOn defaulted false', () async {
      final platform = _FakeWifiPlatform(
        _status(
          state: WifiSsidState.unknown,
          ssid: null,
          poweredOn: false,
        ),
      );
      final result = await _service(platform).prepareSession(
        targetSsid: 'Work',
        deviceIp: '192.168.4.1',
      );
      expect(result.admitted, isFalse);
      expect(result.previous.kind, WifiPreviousKind.unknown);
    });
  });

  group('restorePrevious', () {
    test('no record reports noPreviousNetwork without switching', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));

      expect(
        await _service(platform).restorePrevious(),
        WifiRestoreResult.noPreviousNetwork,
      );
      expect(platform.associates, isEmpty);
    });

    test('being back on the recorded network reports restored and clears it', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(platform.associates, isEmpty);
      expect(service.previousSsid, isNull);
      expect(await service.restorePrevious(), WifiRestoreResult.noPreviousNetwork);
    });

    test('still on the device hotspot switches back through the saved profile', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(ssid: 'Work');
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);
    });

    test('a refused switch-back is a failure that keeps the record', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(ssid: 'Work');
      platform.associateResult = false;
      expect(await service.restorePrevious(), WifiRestoreResult.failed);
      expect(service.previousSsid, 'Home');

      platform.associateError = StateError('switch failed');
      expect(await service.restorePrevious(), WifiRestoreResult.failed);
      expect(
        service.previousSsid,
        'Home',
        reason: 'a failed restore stays retryable',
      );
    });

    test('a refused switch-back times out as a failure', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(
        platform,
        restoreTimeout: const Duration(milliseconds: 10),
      );
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(ssid: 'Work');
      platform.associateGate = Completer<bool>();
      expect(await service.restorePrevious(), WifiRestoreResult.failed);
      expect(service.previousSsid, 'Home');
    });

    test('a third network is never taken over', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(ssid: 'Cafe');
      expect(await service.restorePrevious(), WifiRestoreResult.notOnDeviceHotspot);
      expect(platform.associates, isEmpty);
      expect(service.previousSsid, isNull);

      expect(
        await service.restorePrevious(),
        WifiRestoreResult.noPreviousNetwork,
        reason: 'the record is cleared once, so the second call has nothing to do',
      );
      expect(platform.associates, isEmpty);
    });

    test('S1 unassociated waits then restores through associateSaved', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(state: WifiSsidState.notAssociated, ssid: null);
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(platform.associates, ['Home']);
      expect(service.previousSsid, isNull);
    });

    test('powered-off Wi-Fi reports notOnDeviceHotspot and clears', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);

      platform.status = _status(poweredOn: false, ssid: null);
      expect(await service.restorePrevious(), WifiRestoreResult.notOnDeviceHotspot);
      expect(platform.associates, isEmpty);
      expect(service.previousSsid, isNull);
    });

    test('unreadable states keep the record for a retry', () async {
      Future<WifiNetworkService> recorded(
        _FakeWifiPlatform platform, {
        Duration capabilityTimeout = const Duration(milliseconds: 40),
      }) async {
        final service = _service(
          platform,
          capabilityTimeout: capabilityTimeout,
        );
        expect(
          await service.joinHidden(ssid: 'Work', password: 'pw'),
          WifiJoinResult.joined,
        );
        return service;
      }

      final unsupported = _FakeWifiPlatform(_status(ssid: 'Home'));
      final unsupportedService = await recorded(unsupported);
      unsupported.status = _status(
        supported: false,
        poweredOn: false,
        state: WifiSsidState.unknown,
        ssid: null,
      );
      expect(
        await unsupportedService.restorePrevious(),
        WifiRestoreResult.ssidUnknown,
      );
      expect(unsupportedService.previousSsid, 'Home');

      final unknown = _FakeWifiPlatform(_status(ssid: 'Home'));
      final unknownService = await recorded(unknown);
      unknown.status = _status(state: WifiSsidState.unknown, ssid: null);
      expect(await unknownService.restorePrevious(), WifiRestoreResult.ssidUnknown);
      expect(unknownService.previousSsid, 'Home');

      final throwing = _FakeWifiPlatform(_status(ssid: 'Home'));
      final throwingService = await recorded(throwing);
      throwing.capabilityError = StateError('hal read failed');
      expect(
        await throwingService.restorePrevious(),
        WifiRestoreResult.ssidUnknown,
      );
      expect(throwingService.previousSsid, 'Home');

      final hanging = _FakeWifiPlatform(_status(ssid: 'Home'));
      final hangingService = await recorded(
        hanging,
        capabilityTimeout: const Duration(milliseconds: 10),
      );
      hanging.capabilityGate = Completer<WifiNetworkStatus>();
      expect(
        await hangingService.restorePrevious(),
        WifiRestoreResult.ssidUnknown,
      );
      expect(hangingService.previousSsid, 'Home');
    });

    test('a restore during an in-flight join keeps the record until the late landing', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(platform, joinTimeout: const Duration(milliseconds: 20));

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'the wait timed out; the platform call is still pending',
      );

      // The hotspot has not landed yet, so the Mac is still on the old network.
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(
        service.previousSsid,
        'Home',
        reason: 'an in-flight join must block clearing the record',
      );

      // The late join lands after the first restore already returned; the
      // service must switch back automatically without a second manual call.
      platform.status = _status(ssid: 'Work');
      gate.complete(WifiJoinResult.joined);
      await _until(
        () => platform.associates.isNotEmpty && service.previousSsid == null,
        'the late join landing to restore the previous network',
      );

      expect(
        platform.associates,
        <String>['Home'],
        reason: 'the late landing must switch back without a second restore',
      );
      expect(service.previousSsid, isNull);

      expect(
        await service.restorePrevious(),
        WifiRestoreResult.noPreviousNetwork,
        reason: 'the automatic restore already cleared the record',
      );
      expect(platform.associates, <String>['Home']);
    });

    test('two concurrent restores switch back once', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final service = _service(platform);
      expect(await service.joinHidden(ssid: 'Work', password: 'pw'), WifiJoinResult.joined);
      platform.status = _status(ssid: 'Work');

      final results = await Future.wait(<Future<WifiRestoreResult>>[
        service.restorePrevious(),
        service.restorePrevious(),
      ]);

      expect(results[0], WifiRestoreResult.restored);
      expect(results[1], WifiRestoreResult.noPreviousNetwork);
      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);
    });
  });

  group('late join automatic restore', () {
    test('a late joined landing after a timeout restores once without a manual call', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        joinTimeout: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'the wait times out while the platform call is still pending',
      );
      expect(service.previousSsid, 'Home');
      expect(platform.joins, <List<String>>[
        <String>['Work', 'pw'],
      ]);
      expect(platform.associates, isEmpty);

      platform.status = _status(ssid: 'Work');
      gate.complete(WifiJoinResult.joined);
      await _until(
        () => platform.associates.isNotEmpty && service.previousSsid == null,
        'the late joined landing to restore the previous network',
      );

      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);

      expect(
        await service.restorePrevious(),
        WifiRestoreResult.noPreviousNetwork,
      );
      expect(
        platform.associates,
        <String>['Home'],
        reason: 'the automatic restore happens at most once',
      );
    });

    test('a timed-out join is never upgraded to joined by the subnet probe',
        () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        joinTimeout: const Duration(milliseconds: 20),
      );
      var probes = 0;

      expect(
        await service.joinHidden(
          ssid: 'Work',
          password: 'pw',
          confirmOnHotspot: () async {
            probes++;
            return true;
          },
        ),
        WifiJoinResult.failed,
        reason: 'a Dart-side timeout must stay failed so one owner cleans up',
      );
      expect(probes, 0, reason: 'a timed-out wait never probes for confirmation');
      expect(platform.associates, isEmpty);

      platform.status = _status(ssid: 'Work');
      gate.complete(WifiJoinResult.joined);
      await _until(
        () => platform.associates.isNotEmpty && service.previousSsid == null,
        'the timed-out join to restore exactly once when it lands late',
      );
      expect(platform.associates, <String>['Home']);
      expect(platform.disassociateCalls, 1);
      expect(probes, 0);
      await _settle();
      expect(platform.associates, <String>['Home']);
      expect(platform.disassociateCalls, 1);
    });

    test('a joined landing before the timeout does not restore automatically', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        joinTimeout: const Duration(seconds: 2),
      );

      final pending = service.joinHidden(ssid: 'Work', password: 'pw');
      await _until(
        () => platform.joins.isNotEmpty,
        'the platform join call to start',
      );
      platform.status = _status(ssid: 'Work');
      gate.complete(WifiJoinResult.joined);
      expect(await pending, WifiJoinResult.joined);

      await _settle();
      expect(platform.associates, isEmpty);
      expect(service.previousSsid, 'Home');

      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);
    });

    test('a late non-joined result does not restore and releases the join slot', () async {
      for (final outcome in const <WifiJoinResult>[
        WifiJoinResult.failed,
        WifiJoinResult.notCapable,
        WifiJoinResult.permissionDenied,
      ]) {
        final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
        final gate = Completer<WifiJoinResult>();
        platform.joinGate = gate;
        final service = _service(
          platform,
          joinTimeout: const Duration(milliseconds: 20),
        );

        expect(
          await service.joinHidden(ssid: 'Work', password: 'pw'),
          WifiJoinResult.failed,
          reason: 'the wait times out while the platform call is pending',
        );
        expect(service.previousSsid, 'Home');

        platform.status = _status(ssid: 'Work');
        gate.complete(outcome);
        await _settle();

        expect(
          platform.associates,
          isEmpty,
          reason: '${outcome.name} must not trigger a restore',
        );
        expect(service.previousSsid, 'Home');

        platform.status = _status(ssid: 'Home');
        expect(
          await service.restorePrevious(),
          WifiRestoreResult.restored,
          reason: 'the in-flight guard is released when the wire completes',
        );
        expect(service.previousSsid, isNull);
        expect(platform.associates, isEmpty);

        platform.joinGate = null;
        expect(
          await service.joinHidden(ssid: 'Work', password: 'pw'),
          WifiJoinResult.joined,
          reason: 'a later join works after ${outcome.name}',
        );
        expect(service.previousSsid, 'Home');
      }
    });

    test('a late platform error does not restore and releases the join slot', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        joinTimeout: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(service.previousSsid, 'Home');

      platform.status = _status(ssid: 'Work');
      gate.completeError(StateError('association dropped'));
      await _settle();

      expect(platform.associates, isEmpty);
      expect(service.previousSsid, 'Home');

      platform.status = _status(ssid: 'Home');
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(service.previousSsid, isNull);
      expect(platform.associates, isEmpty);

      platform.joinGate = null;
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(service.previousSsid, 'Home');
    });

    test('automatic restore failure keeps the record and does not retry', () async {
      for (final throwOnAssociate in const <bool>[false, true]) {
        final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
        final gate = Completer<WifiJoinResult>();
        platform.joinGate = gate;
        final service = _service(
          platform,
          joinTimeout: const Duration(milliseconds: 20),
        );

        expect(
          await service.joinHidden(ssid: 'Work', password: 'pw'),
          WifiJoinResult.failed,
        );
        platform.status = _status(ssid: 'Work');
        if (throwOnAssociate) {
          platform.associateError = StateError('switch failed');
        } else {
          platform.associateResult = false;
        }

        gate.complete(WifiJoinResult.joined);
        await _until(
          () => platform.associates.isNotEmpty,
          'the automatic restore attempt',
        );
        await _settle();

        expect(platform.associates, <String>['Home']);
        expect(
          service.previousSsid,
          'Home',
          reason: 'a failed automatic restore stays retryable',
        );

        await _settle();
        expect(
          platform.associates,
          <String>['Home'],
          reason: 'the automatic restore must not retry on its own',
        );

        platform.associateError = null;
        platform.associateResult = true;
        expect(await service.restorePrevious(), WifiRestoreResult.restored);
        expect(platform.associates, <String>['Home', 'Home']);
        expect(service.previousSsid, isNull);
      }
    });

    test('a late joined landing on a third network clears the record without switching', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        joinTimeout: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      platform.status = _status(ssid: 'Cafe');
      gate.complete(WifiJoinResult.joined);
      await _until(
        () => service.previousSsid == null,
        'the automatic restore to settle on a third network',
      );

      expect(platform.associates, isEmpty);
      expect(service.previousSsid, isNull);
      expect(
        await service.restorePrevious(),
        WifiRestoreResult.noPreviousNetwork,
      );
      expect(platform.associates, isEmpty);
    });

    test('a cleared record and a later attempt are not touched by the old wire', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        joinTimeout: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      platform.status = _status(ssid: 'Work');
      gate.complete(WifiJoinResult.joined);
      await _until(
        () => platform.associates.isNotEmpty && service.previousSsid == null,
        'the late joined landing to restore the previous network',
      );
      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);

      platform.status = _status(ssid: 'Office');
      platform.joinGate = null;
      expect(
        await service.joinHidden(ssid: 'Cafe', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(service.previousSsid, 'Office');

      platform.status = _status(ssid: 'Cafe');
      await _settle();
      expect(
        platform.associates,
        <String>['Home'],
        reason: 'the old wire must not trigger a second restore',
      );
      expect(
        service.previousSsid,
        'Office',
        reason: 'the new attempt record must stay intact',
      );

      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(platform.associates, <String>['Home', 'Office']);
      expect(service.previousSsid, isNull);
    });

    test('a rejected join during the stuck wire leaves the original record and target', () async {
      final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
      final gate = Completer<WifiJoinResult>();
      platform.joinGate = gate;
      final service = _service(
        platform,
        joinTimeout: const Duration(milliseconds: 20),
      );

      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(
        await service.joinHidden(ssid: 'Cafe', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'the timed-out wire still holds the in-flight slot',
      );
      expect(platform.joins, <List<String>>[
        <String>['Work', 'pw'],
      ]);
      expect(
        service.previousSsid,
        'Home',
        reason: 'the rejected attempt must not rewrite the record',
      );

      platform.status = _status(ssid: 'Work');
      gate.complete(WifiJoinResult.joined);
      await _until(
        () => platform.associates.isNotEmpty && service.previousSsid == null,
        'the late joined landing to restore the original network',
      );
      expect(platform.associates, <String>['Home']);
      expect(service.previousSsid, isNull);

      platform.joinGate = null;
      expect(
        await service.joinHidden(ssid: 'Cafe', password: 'pw'),
        WifiJoinResult.joined,
      );
      expect(service.previousSsid, 'Home');
    });
  });

  group('service and platform adapter', () {
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, null);
    });

    test('the shared instance is one instance', () {
      expect(
        identical(WifiNetworkService.instance, WifiNetworkService.instance),
        isTrue,
      );
    });

    test('the wire names are the documented ones', () {
      expect(WifiJoinResult.values.map((value) => value.name), const [
        'joined',
        'notCapable',
        'wifiOff',
        'permissionDenied',
        'adminRequired',
        'notFound',
        'failed',
      ]);
      expect(WifiSsidState.values.map((value) => value.name), const [
        'known',
        'unnamed',
        'notAssociated',
        'unknown',
      ]);
      expect(WifiRestoreResult.values.map((value) => value.name), const [
        'restored',
        'left',
        'noPreviousNetwork',
        'notOnDeviceHotspot',
        'ssidUnknown',
        'failed',
      ]);
      expect(MethodChannelWifiNetworkPlatform.channelName, 'soundcore/wifi');
      expect(MethodChannelWifiNetworkPlatform.capabilityMethod, 'capability');
      expect(MethodChannelWifiNetworkPlatform.joinHiddenMethod, 'joinHidden');
      expect(
        MethodChannelWifiNetworkPlatform.associateSavedMethod,
        'associateSaved',
      );
      expect(
        MethodChannelWifiNetworkPlatform.disassociateMethod,
        'disassociate',
      );
    });

    void mockChannel(Future<Object?> Function(MethodCall call) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, handler);
    }

    test('capability decodes the native dictionary', () async {
      mockChannel((call) async {
        expect(call.method, 'capability');
        return <String, Object?>{
          'supported': true,
          'poweredOn': true,
          'ssidState': 'known',
          'ssid': 'Work',
        };
      });

      const platform = MethodChannelWifiNetworkPlatform();
      final status = await platform.capability();

      expect(status.supported, isTrue);
      expect(status.ssidState, WifiSsidState.known);
      expect(status.ssid, 'Work');
    });

    test('capability failures degrade to unknown', () async {
      const platform = MethodChannelWifiNetworkPlatform();

      mockChannel((call) async => throw PlatformException(code: 'boom'));
      expect((await platform.capability()).ssidState, WifiSsidState.unknown);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, null);
      final missing = await platform.capability();
      expect(missing.supported, isFalse);
      expect(missing.ssidState, WifiSsidState.unknown);
    });

    test('joinHidden maps the native outcome', () async {
      const platform = MethodChannelWifiNetworkPlatform();

      mockChannel((call) async {
        expect(call.method, 'joinHidden');
        expect(call.arguments, <String, Object?>{
          'ssid': 'Work',
          'password': 'pw',
        });
        return 'joined';
      });
      expect(
        await platform.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.joined,
      );

      mockChannel((call) async => throw PlatformException(code: 'bad_args'));
      expect(
        await platform.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
        reason: 'bad arguments are a failed association, not a missing feature',
      );

      mockChannel((call) async => 'permissionDenied');
      expect(
        await platform.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.permissionDenied,
      );

      mockChannel((call) async => 42);
      expect(
        await platform.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, null);
      expect(
        await platform.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.notCapable,
      );
    });

    test('associateSaved only accepts true', () async {
      const platform = MethodChannelWifiNetworkPlatform();

      mockChannel((call) async {
        expect(call.method, 'associateSaved');
        expect(call.arguments, <String, Object?>{'ssid': 'Home'});
        return true;
      });
      expect(await platform.associateSaved(ssid: 'Home'), isTrue);

      mockChannel((call) async => false);
      expect(await platform.associateSaved(ssid: 'Home'), isFalse);

      mockChannel((call) async => throw PlatformException(code: 'boom'));
      expect(await platform.associateSaved(ssid: 'Home'), isFalse);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, null);
      expect(await platform.associateSaved(ssid: 'Home'), isFalse);
    });

    test('a service without a native handler never throws', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, null);
      final service = WifiNetworkService();

      expect(await service.canAutoJoin, isFalse);
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.notCapable,
      );
      expect(
        await service.restorePrevious(),
        WifiRestoreResult.noPreviousNetwork,
      );
    });
  });

  group('joinHidden retry preserves prepared previous network snapshot', () {
    test(
      'retrying joinHidden after a disturbed notAssociated state keeps original Home SSID',
      () async {
        final platform = _FakeWifiPlatform(
          _status(ssid: 'HomeWiFi', canDisassociate: true),
        );
        final service = _service(platform);

        final prepared = await service.prepareSession(
          targetSsid: 'WiFi-123456',
          deviceIp: '192.168.4.1',
          writeJournal: false,
        );
        expect(prepared.previous.kind, WifiPreviousKind.named);
        expect(prepared.previous.ssid, 'HomeWiFi');

        // First join attempt fails and leaves Wi-Fi disassociated.
        platform.joinResult = WifiJoinResult.failed;
        expect(
          await service.joinHidden(
            ssid: 'WiFi-123456',
            password: 'password123',
            confirmOnHotspot: () async => false,
          ),
          WifiJoinResult.failed,
        );

        platform.status = _status(
          state: WifiSsidState.notAssociated,
          ssid: null,
          canDisassociate: true,
        );
        platform.joinResult = WifiJoinResult.joined;

        // Second join attempt succeeds while status was disturbed; the original
        // pre-export snapshot ('HomeWiFi') must NOT be overwritten.
        expect(
          await service.joinHidden(
            ssid: 'WiFi-123456',
            password: 'password123',
            confirmOnHotspot: () async => true,
          ),
          WifiJoinResult.joined,
        );

        platform.status = _status(ssid: 'WiFi-123456', canDisassociate: true);
        expect(
          await service.leave(isOnHotspot: () async => false),
          WifiLeaveResult.left,
        );
        expect(
          await service.restorePrevious(isOnHotspot: () async => false),
          WifiRestoreResult.restored,
        );
        expect(platform.associates, <String>['HomeWiFi']);
      },
    );
  });
}
