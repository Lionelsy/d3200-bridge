// Regression test for the Wi-Fi capability status parser accepting a malformed
// `ssidState` as a missing one.
//
// Contract: `WifiNetworkStatus.fromChannel` only falls back to the `ssid`
// field when `ssidState` is *missing*; a present but invalid `ssidState`
// (non-string or unknown string) is a malformed field and must degrade to the
// conservative `unknown` state instead of proving an association. Otherwise a
// hostile/garbled channel reply with a leftover `ssid` can make `joinHidden`
// treat the current network as known and start an association, and let
// `restorePrevious` act on an unproven SSID.

import 'package:anker_recorder/platform/wifi_network_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _StubPlatform implements WifiNetworkPlatform {
  _StubPlatform(this.status);

  final WifiNetworkStatus status;
  final List<String> joins = <String>[];

  @override
  Future<WifiNetworkStatus> capability() =>
      Future<WifiNetworkStatus>.value(status);

  @override
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  }) {
    joins.add(ssid);
    return Future<WifiJoinResult>.value(WifiJoinResult.joined);
  }

  @override
  Future<bool> associateSaved({required String ssid}) =>
      Future<bool>.value(true);

  @override
  Future<WifiDisassociateResult> disassociate() async =>
      const WifiDisassociateResult(ok: true, stillAssociated: false);
}

void main() {
  group('malformed ssidState must not prove an association', () {
    test('a non-string ssidState degrades to unknown despite a valid ssid', () {
      final status = WifiNetworkStatus.fromChannel(const <String, Object?>{
        'supported': true,
        'poweredOn': true,
        'ssidState': 3,
        'ssid': 'Work',
      });

      expect(status.ssidState, WifiSsidState.unknown);
      expect(status.ssid, isNull);
      expect(status.hasKnownSsid, isFalse);
    });

    test('an unknown ssidState string degrades to unknown', () {
      final status = WifiNetworkStatus.fromChannel(const <String, Object?>{
        'supported': true,
        'poweredOn': true,
        'ssidState': 'bogus',
        'ssid': 'Work',
      });

      expect(status.ssidState, WifiSsidState.unknown);
      expect(status.ssid, isNull);
      expect(status.hasKnownSsid, isFalse);
    });

    test('missing ssidState still falls back to the ssid field', () {
      final status = WifiNetworkStatus.fromChannel(const <String, Object?>{
        'supported': true,
        'poweredOn': true,
        'ssid': 'Work',
      });

      expect(status.ssidState, WifiSsidState.known);
      expect(status.ssid, 'Work');
      expect(status.hasKnownSsid, isTrue);
    });

    test('the service refuses to join from a malformed status', () async {
      final status = WifiNetworkStatus.fromChannel(const <String, Object?>{
        'supported': true,
        'poweredOn': true,
        'ssidState': 3,
        'ssid': 'Home',
      });
      final platform = _StubPlatform(status);
      final service = WifiNetworkService(
        platform: platform,
        capabilityTimeout: const Duration(milliseconds: 40),
        joinTimeout: const Duration(milliseconds: 40),
        restoreTimeout: const Duration(milliseconds: 40),
      );

      expect(await service.canAutoJoin, isFalse);
      expect(
        await service.joinHidden(ssid: 'Work', password: 'pw'),
        WifiJoinResult.failed,
      );
      expect(platform.joins, isEmpty);
      expect(service.previousSsid, isNull);
    });
  });
}
