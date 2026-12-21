// Capability-gated Wi-Fi auto-join seam for the export service.
//
// The export layer talks to this narrow interface only; the platform
// implementation maps the native Wi-Fi network service onto it. All methods
// are safe to call without touching a real network in tests.

import '../platform/wifi_network_service.dart';

export '../platform/wifi_network_service.dart';

enum WifiAutoJoinStatus {
  joined,
  notCapable,
  wifiOff,
  permissionDenied,
  adminRequired,
  notFound,
  failed,
  timeout,
}

abstract class WifiAutoJoiner {
  /// Whether automatic joining is currently possible.
  ///
  /// Must never prompt the user or join anything itself.
  Future<bool> get canAutoJoin;

  /// Snapshots the current network (S1/S2/S3) and writes the session journal.
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
  });

  /// Join the hidden device hotspot.
  ///
  /// [confirmOnHotspot] is the subnet probe used to confirm the association
  /// when the native call reports failure/timeout or returns early.
  /// Expected failures are reported through [WifiAutoJoinStatus] rather than
  /// thrown. Implementations must never log the SSID or password.
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
  });

  /// Disconnect from the device hotspot (procedure L).
  Future<WifiLeaveResult> leave({Future<bool> Function()? isOnHotspot});

  /// Restore the network that was active before joining the device hotspot
  /// (procedure R).
  ///
  /// Idempotent, silent, bounded and never throws; it is a no-op when the
  /// current network is not the device hotspot.
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  });

  /// Clears a prepared session/journal without any platform call.
  Future<void> clearSession();

  /// Fast shutdown hook: disconnect now if still on the hotspot, keep journal.
  Future<void> leaveForShutdown();

  /// Startup recovery of a journal left by a crash.
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  });
}
