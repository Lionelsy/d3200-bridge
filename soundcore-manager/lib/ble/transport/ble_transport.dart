import 'dart:async';
import 'dart:typed_data';

import '../ble_types.dart';

/// Platform BLE capabilities required by `BleService`.
///
/// Production implementation: `MethodChannelBleTransport`. Tests inject a
/// fake transport; no BLE hardware or platform channel is touched otherwise.
///
/// Error contract for implementations: every failed operation throws a
/// `PlatformException` with `code` set to the operation name (`connect`,
/// `disconnect`, `discoverServices`, `setNotifyValue`, `writeCharacteristic`,
/// `startScan` or `getSystemDevices`), `message` carrying the technical
/// reason (timeouts contain `timeout`; a lost link uses the exact text
/// `device is disconnected`) and `details` set to the remote identifier when
/// the operation targets a device.
abstract interface class BleTransport {
  // ── Adapter ───────────────────────────────────────────────────────────

  /// Each subscriber first receives the current state, then subsequent
  /// changes.
  Stream<BluetoothAdapterState> get adapterState;

  /// Most recently known adapter state; `unknown` before the first snapshot.
  BluetoothAdapterState get adapterStateNow;

  Future<bool> isSupported();

  // ── Scanning ──────────────────────────────────────────────────────────

  bool get isScanningNow;

  /// Starts a scan round. A non-null [timeout] stops the scan on the platform
  /// when it elapses; null scans until [stopScan].
  Future<void> startScan({Duration? timeout});

  Future<void> stopScan();

  /// Each event is a single-element list describing one new advertisement.
  /// Old scan rounds are never replayed: stale events are dropped internally.
  Stream<List<ScanResult>> get onScanResults;

  // ── Devices ───────────────────────────────────────────────────────────

  /// Remote ids currently connected by this app.
  List<String> get connectedRemoteIds;

  /// Remote ids the system reports as connected for the given service UUIDs
  /// (includes connections owned by other apps).
  Future<List<String>> systemDevices(List<Guid> withServices);

  /// Lazily constructed device handle; does not touch the platform.
  BleRemoteDevice peer(String remoteId);

  Future<void> dispose();
}

abstract interface class BleRemoteDevice {
  String get remoteId;
  String get platformName;
  bool get isConnected;

  /// Current MTU/maximum write length reported by the last service discovery;
  /// zero before the first successful discovery.
  int get mtuNow;

  /// Each subscriber first receives the current state (disconnected until a
  /// connected event is observed), then subsequent state events. A failed
  /// connect attempt reports a `disconnected` event even when the link never
  /// reached `connected`.
  Stream<BluetoothConnectionState> get connectionState;

  /// Requests a direct connection. Returning normally means the request was
  /// accepted; link readiness is reported through [connectionState]. If the
  /// link is not established within [timeout], the platform cancels it.
  Future<void> connect({required Duration timeout});

  Future<void> disconnect();

  Future<List<BleGattService>> discoverServices();

  /// Cancels [subscription] when this device disconnects.
  void cancelWhenDisconnected(StreamSubscription<void> subscription);
}

abstract interface class BleGattService {
  Guid get uuid;
  List<BleGattCharacteristic> get characteristics;
}

abstract interface class BleGattCharacteristic {
  Guid get uuid;
  CharacteristicProperties get properties;

  Future<void> setNotifyValue(bool enable);

  /// Only notification/read values arriving after subscription (plus values
  /// buffered for this notify epoch before the first listener attaches), in
  /// arrival order. Old values are never replayed.
  Stream<Uint8List> get onValueReceived;

  Future<void> write(List<int> value, {bool withoutResponse = false});
}
