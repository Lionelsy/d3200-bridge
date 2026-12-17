// Capability-gated Wi-Fi auto-join seam for the export service.
//
// The export layer talks to this narrow interface only; the platform
// implementation maps the native Wi-Fi network service onto it. All methods
// are safe to call without touching a real network in tests.

enum WifiAutoJoinStatus { joined, notCapable, permissionDenied, failed, timeout }

abstract class WifiAutoJoiner {
  /// Whether automatic joining is currently possible.
  ///
  /// Must never prompt the user or join anything itself.
  Future<bool> get canAutoJoin;

  /// Join the hidden device hotspot.
  ///
  /// Expected failures are reported through [WifiAutoJoinStatus] rather than
  /// thrown. Implementations must never log the SSID or password.
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
  });

  /// Restore the network that was active before joining the device hotspot.
  ///
  /// Idempotent, silent, bounded and never throws; it is a no-op when the
  /// current network is not the device hotspot.
  Future<void> restorePrevious();
}
