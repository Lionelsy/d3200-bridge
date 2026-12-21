// Regression test for concurrent joinHidden admission in WifiNetworkService.
//
// Correct behavior asserted here:
//   * a second joinHidden call issued while the first is still waiting on the
//     capability read is refused fail-fast (failed) and never reaches the
//     platform, so at most one platform join can be in flight at a time;
//   * a restore on the previous network must not clear the join record while
//     the issued platform join is still unresolved (late landing guard).

import 'dart:async';

import 'package:anker_recorder/platform/wifi_network_service.dart';
import 'package:flutter_test/flutter_test.dart';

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

/// Fake platform whose capability and join calls can each be held open with a
/// completer so concurrency windows are deterministic.
class _GatedWifiPlatform implements WifiNetworkPlatform {
  _GatedWifiPlatform(this.status);

  WifiNetworkStatus status;
  Completer<WifiNetworkStatus>? capabilityGate;
  final List<String> joins = <String>[];
  final List<Completer<WifiJoinResult>> joinGates =
      <Completer<WifiJoinResult>>[];
  final List<String> associates = <String>[];

  @override
  Future<WifiNetworkStatus> capability() {
    final gate = capabilityGate;
    if (gate != null) return gate.future;
    return Future<WifiNetworkStatus>.value(status);
  }

  @override
  Future<WifiJoinResult> joinHidden({
    required String ssid,
    required String password,
  }) {
    joins.add(ssid);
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
    status = _status(state: WifiSsidState.notAssociated, ssid: null);
    return const WifiDisassociateResult(ok: true, stillAssociated: false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a concurrent join during the capability wait is refused and never '
    'drops the restore guard',
    () async {
      final platform = _GatedWifiPlatform(_status(ssid: 'Home'));
      final capabilityGate = Completer<WifiNetworkStatus>();
      platform.capabilityGate = capabilityGate;
      final service = WifiNetworkService(
        platform: platform,
        capabilityTimeout: const Duration(seconds: 5),
        joinTimeout: const Duration(seconds: 5),
        restoreTimeout: const Duration(seconds: 5),
      );
      addTearDown(() {
        for (final gate in platform.joinGates) {
          if (!gate.isCompleted) gate.complete(WifiJoinResult.joined);
        }
      });

      final first = service.joinHidden(ssid: 'Work', password: 'pw');
      final second = service.joinHidden(ssid: 'Work', password: 'pw');
      await pumpEventQueue();

      capabilityGate.complete(_status(ssid: 'Home'));
      await pumpEventQueue();

      // Only the first call may issue a platform join; the concurrent call
      // must be refused at admission instead of issuing a second association.
      expect(
        platform.joins,
        <String>['Work'],
        reason:
            'a join already in progress must reject a concurrent joinHidden, '
            'even while the first call is still waiting on capability()',
      );

      // The refused call resolves as failed without waiting for the join.
      final secondResult = await second.timeout(
        const Duration(milliseconds: 100),
        onTimeout: () => WifiJoinResult.joined,
      );
      expect(secondResult, WifiJoinResult.failed);

      // While the issued platform join is unresolved, a restore on the old
      // network reports restored but must keep the record for the late landing.
      platform.capabilityGate = null;
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(
        service.previousSsid,
        'Home',
        reason: 'the record must stay while a platform join is still in flight',
      );

      // Once the platform join completes, the next restore clears the record.
      platform.joinGates.single.complete(WifiJoinResult.joined);
      expect(await first, WifiJoinResult.joined);
      await pumpEventQueue();
      expect(await service.restorePrevious(), WifiRestoreResult.restored);
      expect(service.previousSsid, isNull);
    },
  );
}
