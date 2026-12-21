// Regression test for concurrent `WifiNetworkService.joinHidden` admission
// and the in-flight join guard.
//
// When two `joinHidden` calls overlap while the capability read of the first
// is still pending, only one association may be issued: the second call must
// fail fast (`failed`) instead of racing a second platform association, and
// the restore guard must stay consistent afterwards. A completed platform join
// must never disarm the guard while another association can still land, or a
// restore would clear the record for a late landing that can no longer be
// undone.
//
// Nothing here runs a real association: every call goes through an injected
// platform fake with explicit completers.

import 'dart:async';

import 'package:anker_recorder/platform/wifi_network_service.dart';
import 'package:flutter_test/flutter_test.dart';

WifiNetworkStatus _status({String ssid = 'Home'}) => WifiNetworkStatus(
  supported: true,
  poweredOn: true,
  ssidState: WifiSsidState.known,
  ssid: ssid,
);

/// Fake platform whose capability and join futures are completed explicitly by
/// the test, so both calls can be held at every asynchronous boundary.
class _FakeWifiPlatform implements WifiNetworkPlatform {
  _FakeWifiPlatform(this.status);

  WifiNetworkStatus status;

  /// While true, [capability] waits for an explicit completer; once cleared it
  /// answers immediately so a later restore can read the current network.
  bool holdCapability = true;
  final List<Completer<WifiNetworkStatus>> capabilityGates =
      <Completer<WifiNetworkStatus>>[];
  final List<Completer<WifiJoinResult>> joinGates =
      <Completer<WifiJoinResult>>[];
  final List<List<String>> joins = <List<String>>[];
  final List<String> associates = <String>[];

  @override
  Future<WifiNetworkStatus> capability() {
    if (!holdCapability) return Future<WifiNetworkStatus>.value(status);
    final gate = Completer<WifiNetworkStatus>();
    capabilityGates.add(gate);
    return gate.future;
  }

  @override
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  }) {
    joins.add(<String>[ssid, password]);
    final gate = Completer<WifiJoinResult>();
    joinGates.add(gate);
    return gate.future;
  }

  @override
  Future<bool> associateSaved({required String ssid}) async {
    associates.add(ssid);
    return true;
  }

  @override
  Future<WifiDisassociateResult> disassociate() async {
    status = WifiNetworkStatus(
      supported: true,
      poweredOn: true,
      ssidState: WifiSsidState.notAssociated,
      canDisassociate: true,
    );
    return const WifiDisassociateResult(ok: true, stillAssociated: false);
  }
}

/// Lets pending microtasks and zero-duration timers run.
Future<void> _settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('overlapping joinHidden calls issue only one association', () async {
    final platform = _FakeWifiPlatform(_status(ssid: 'Home'));
    final service = WifiNetworkService(
      platform: platform,
      capabilityTimeout: const Duration(seconds: 1),
      joinTimeout: const Duration(seconds: 1),
      restoreTimeout: const Duration(seconds: 1),
    );

    final first = service.joinHidden(ssid: 'Work', password: 'pw');
    final second = service.joinHidden(ssid: 'Cafe', password: 'pw');
    await _settle();

    // Answer every capability read that was actually started. Admission rejects
    // the second call before it can start a second association.
    var completed = 0;
    while (completed < platform.capabilityGates.length) {
      platform.capabilityGates[completed++].complete(platform.status);
      await _settle();
    }

    expect(
      platform.joins,
      <List<String>>[
        <String>['Work', 'pw'],
      ],
      reason:
          'a second joinHidden call overlapping the first must be rejected, '
          'never allowed to launch a second platform association',
    );
    expect(await second, WifiJoinResult.failed);

    expect(platform.joinGates, hasLength(1));
    platform.joinGates.single.complete(WifiJoinResult.failed);
    expect(await first, WifiJoinResult.failed);

    // With no association left in flight, the record can be cleared safely.
    platform.holdCapability = false;
    expect(await service.restorePrevious(), WifiRestoreResult.restored);
    expect(service.previousSsid, isNull);
    expect(platform.associates, isEmpty);
  });
}
