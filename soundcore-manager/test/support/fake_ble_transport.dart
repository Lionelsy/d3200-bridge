import 'dart:async';
import 'dart:collection';

import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/ble/transport/ble_transport.dart';
import 'package:flutter/services.dart';

/// In-memory [BleTransport] for host tests.
///
/// No platform channel, radio or device is touched. Tests push events through
/// [emitAdapterState], [emitRawScanResult], [emitConnection] and
/// [FakeBleGattCharacteristic.emitValue], configure response failures and
/// hooks on this object (or on a peer/characteristic), and inspect the
/// recorded calls and counters.
class FakeBleTransport implements BleTransport {
  FakeBleTransport({
    BluetoothAdapterState initialAdapterState = BluetoothAdapterState.on,
  }) : _initialAdapterState = initialAdapterState,
       _adapterState = initialAdapterState;

  final BluetoothAdapterState _initialAdapterState;

  // ── Adapter ──────────────────────────────────────────────────────────

  BluetoothAdapterState _adapterState;
  StreamController<BluetoothAdapterState> _adapterUpdates =
      StreamController<BluetoothAdapterState>.broadcast();

  @override
  BluetoothAdapterState get adapterStateNow => _adapterState;

  @override
  Stream<BluetoothAdapterState> get adapterState {
    return Stream<BluetoothAdapterState>.multi((controller) {
      if (disposed) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      final subscription = _adapterUpdates.stream.listen(
        controller.add,
        onError: controller.addError,
        onDone: () {
          if (!controller.isClosed) unawaited(controller.close());
        },
      );
      // Each subscriber first receives the current snapshot.
      controller.add(_adapterState);
      controller.onCancel = () {
        unawaited(subscription.cancel());
      };
    }, isBroadcast: true);
  }

  /// Pushes a new adapter state.
  ///
  /// By default a repeated value does not emit a change event; pass
  /// `force: true` to deliver a duplicate state through the stream (used to
  /// exercise downstream duplicate-state guards). A non-`on` state also stops
  /// an active scan round and drops buffered scan events, mirroring the native
  /// radio teardown. Subscribers that attach later first receive the current
  /// state.
  void emitAdapterState(BluetoothAdapterState state, {bool force = false}) {
    if (disposed) return;
    final changed = _adapterState != state;
    if (!changed && !force) return;
    _adapterState = state;
    if (state != BluetoothAdapterState.on) {
      _isScanningNow = false;
      _pendingScanEvents.clear();
    }
    if (!_adapterUpdates.isClosed) _adapterUpdates.add(state);
  }

  bool supported = true;
  int isSupportedCalls = 0;

  @override
  Future<bool> isSupported() async {
    isSupportedCalls++;
    return supported;
  }

  // ── Scanning ─────────────────────────────────────────────────────────

  int startScanCalls = 0;
  int stopScanCalls = 0;
  Duration? lastStartScanTimeout;
  final List<Duration?> startScanTimeouts = <Duration?>[];
  Object? startScanError;
  Object? stopScanError;
  FutureOr<dynamic> Function(Duration? timeout)? onStartScan;
  FutureOr<dynamic> Function()? onStopScan;

  bool _isScanningNow = false;
  bool _scanStopped = false;
  int _currentScanId = 0;

  /// When true, [stopScan] leaves [isScanningNow] reporting `true` (a platform
  /// that has not yet confirmed the scan stopped) while blocking scan results
  /// and dropping buffered events, so `BleService` exercises its bounded
  /// stop-wait timeout path.
  bool keepScanningAfterStop = false;

  @override
  bool get isScanningNow => _isScanningNow;

  /// Identifier assigned by the most recent successful [startScan].
  int get currentScanId => _currentScanId;

  final List<List<ScanResult>> _pendingScanEvents = <List<ScanResult>>[];
  final List<MultiStreamController<List<ScanResult>>> _scanSubscribers =
      <MultiStreamController<List<ScanResult>>>[];

  @override
  Future<void> startScan({Duration? timeout}) async {
    if (disposed) return;
    startScanCalls++;
    lastStartScanTimeout = timeout;
    startScanTimeouts.add(timeout);
    // A new round starts clean: results from the previous round are stale.
    _pendingScanEvents.clear();
    _isScanningNow = false;
    _scanStopped = false;
    final error = startScanError;
    if (error != null) throw error;
    _currentScanId++;
    _isScanningNow = true;
    final hook = onStartScan;
    if (hook != null) {
      try {
        await hook(timeout);
      } catch (_) {
        _isScanningNow = false;
        _scanStopped = true;
        _pendingScanEvents.clear();
        rethrow;
      }
    }
  }

  @override
  Future<void> stopScan() async {
    if (disposed) return;
    stopScanCalls++;
    final error = stopScanError;
    if (error != null) throw error;
    final hook = onStopScan;
    if (hook != null) await hook();
    _scanStopped = true;
    if (!keepScanningAfterStop) {
      _isScanningNow = false;
    }
    _pendingScanEvents.clear();
  }

  @override
  Stream<List<ScanResult>> get onScanResults {
    return Stream<List<ScanResult>>.multi((controller) {
      if (disposed) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      _scanSubscribers.add(controller);
      if (_pendingScanEvents.isNotEmpty) {
        final pending = List<List<ScanResult>>.of(_pendingScanEvents);
        _pendingScanEvents.clear();
        for (final event in pending) {
          if (!controller.isClosed) controller.add(event);
        }
      }
      controller.onCancel = () {
        _scanSubscribers.remove(controller);
      };
    }, isBroadcast: true);
  }

  /// Pushes one advertisement tagged with [scanId].
  ///
  /// Mirrors the production port's `scan_id` filter: an advertisement tagged
  /// with an older round, or arriving while not scanning, is dropped before
  /// reaching any subscriber. When a round has no subscriber yet, accepted
  /// events are buffered until the first listener attaches (bounded, oldest
  /// dropped), and the buffer is cleared by [startScan], [stopScan] and
  /// [dispose].
  void emitRawScanResult({
    required int scanId,
    ScanResult? result,
    String remoteId = '',
    String platformName = '',
    String advName = '',
    bool connectable = true,
    int rssi = -50,
    int? txPowerLevel,
    Map<int, List<int>> manufacturerData = const <int, List<int>>{},
    Map<Guid, List<int>> serviceData = const <Guid, List<int>>{},
    List<Guid> serviceUuids = const <Guid>[],
    DateTime? timeStamp,
  }) {
    if (disposed) return;
    if (!_isScanningNow || _scanStopped || scanId != _currentScanId) return;
    final resolved =
        result ??
        ScanResult(
          remoteId: remoteId,
          platformName: platformName,
          advertisementData: AdvertisementData(
            advName: advName,
            connectable: connectable,
            manufacturerData: manufacturerData,
            serviceData: serviceData,
            serviceUuids: serviceUuids,
            txPowerLevel: txPowerLevel,
          ),
          rssi: rssi,
          timeStamp: timeStamp ?? DateTime.now(),
        );
    final key = _remoteKey(resolved.remoteId);
    if (resolved.platformName.isNotEmpty) {
      _platformNames[key] = resolved.platformName;
    }
    _emitScanEvent(<ScanResult>[resolved]);
  }

  /// Pushes [result] for the current scan round (or [scanId] when given).
  void emitScanResult(ScanResult result, {int? scanId}) {
    emitRawScanResult(scanId: scanId ?? _currentScanId, result: result);
  }

  void _emitScanEvent(List<ScanResult> event) {
    if (disposed) return;
    if (_scanSubscribers.isNotEmpty) {
      for (final controller
          in List<MultiStreamController<List<ScanResult>>>.of(
            _scanSubscribers,
          )) {
        if (!controller.isClosed) controller.add(event);
      }
      return;
    }
    _pendingScanEvents.add(event);
    if (_pendingScanEvents.length > 1024) {
      _pendingScanEvents.removeAt(0);
    }
  }

  // ── Devices and connections ──────────────────────────────────────────

  final LinkedHashMap<String, String> _connectedIds =
      LinkedHashMap<String, String>();
  final Map<String, BluetoothConnectionState> _connectionStates =
      <String, BluetoothConnectionState>{};
  final Map<String, FakeBleRemoteDevice> _peers =
      <String, FakeBleRemoteDevice>{};
  final Map<String, String> _platformNames = <String, String>{};
  final Map<String, List<StreamSubscription<void>>> _disconnectCancels =
      <String, List<StreamSubscription<void>>>{};
  final Set<FakeBleGattCharacteristic> _allCharacteristics =
      <FakeBleGattCharacteristic>{};

  @override
  List<String> get connectedRemoteIds =>
      List<String>.unmodifiable(_connectedIds.values);

  @override
  FakeBleRemoteDevice peer(String remoteId) {
    return _peers.putIfAbsent(
      remoteId,
      () => FakeBleRemoteDevice._(this, remoteId),
    );
  }

  /// Whether writes without response can be accepted for [remoteId] right
  /// now. Mirrors the platform radio capability flag; defaults to true.
  bool canSendWriteWithoutResponse(String remoteId) =>
      peer(remoteId).canSendWriteWithoutResponse;

  /// Sets the cached platform name reported by [FakeBleRemoteDevice.platformName].
  void setPlatformName(String remoteId, String platformName) {
    _platformNames[_remoteKey(remoteId)] = platformName;
  }

  /// Emits a link state for [remoteId]. Every peer handle for the same
  /// normalized id receives the change and drops its MTU until the next
  /// discovery; subscribers attaching later receive the current state first.
  /// Disconnecting also cancels subscriptions registered through
  /// [BleRemoteDevice.cancelWhenDisconnected].
  void emitConnection(String remoteId, {required bool connected}) {
    if (disposed) return;
    final key = _remoteKey(remoteId);
    final state = connected
        ? BluetoothConnectionState.connected
        : BluetoothConnectionState.disconnected;
    final previous = _connectionStates[key];
    final changed = previous != state;
    _connectionStates[key] = state;
    if (connected) {
      _connectedIds[key] = remoteId;
    } else {
      _connectedIds.remove(key);
    }
    if (changed) {
      // Buffered characteristic values and negotiated MTU never cross a
      // connection boundary. A duplicate state push carries no boundary.
      _resetNotificationsForRemote(key);
      for (final peer in List<FakeBleRemoteDevice>.of(_peers.values)) {
        if (peer._key != key) continue;
        peer._resetMtu();
        peer._broadcastState(state);
      }
    }
    if (!connected) {
      _cancelDisconnectSubscriptions(key);
    }
  }

  /// Starts a new connect attempt for [key]: a previous attempt's terminal
  /// disconnect must read as a state change for the fresh link-up waiter.
  void _prepareConnectRequest(String key) {
    if (_connectionStates[key] != BluetoothConnectionState.connected) {
      _connectionStates.remove(key);
    }
  }

  /// Cancels every subscription registered through
  /// [BleRemoteDevice.cancelWhenDisconnected] for [remoteId].
  void cancelSubscriptionsFor(String remoteId) {
    _cancelDisconnectSubscriptions(_remoteKey(remoteId));
  }

  void _cancelSubscription(StreamSubscription<void> subscription) {
    try {
      unawaited(
        subscription.cancel().then<void>((_) {}, onError: (Object _) {}),
      );
    } catch (_) {}
  }

  void _cancelDisconnectSubscriptions(String key) {
    final subscriptions = _disconnectCancels.remove(key);
    if (subscriptions == null) return;
    for (final subscription in subscriptions) {
      _cancelSubscription(subscription);
    }
  }

  void _registerDisconnectCancellation(
    String key,
    StreamSubscription<void> subscription,
  ) {
    final connected =
        _connectionStates[key] == BluetoothConnectionState.connected;
    if (disposed || !connected) {
      // Already down (or never connected): no future disconnect event will
      // arrive, so cancel immediately.
      _cancelSubscription(subscription);
      return;
    }
    _disconnectCancels.putIfAbsent(key, () => <StreamSubscription<void>>[]).add(
      subscription,
    );
  }

  void _registerCharacteristic(FakeBleGattCharacteristic characteristic) {
    _allCharacteristics.add(characteristic);
  }

  void _resetNotificationsForRemote(String key) {
    for (final characteristic in List<FakeBleGattCharacteristic>.of(
      _allCharacteristics,
    )) {
      if (characteristic._remoteKey == key) {
        characteristic._resetNotificationSession();
      }
    }
  }

  bool _isConnected(String remoteId) =>
      _connectionStates[_remoteKey(remoteId)] ==
      BluetoothConnectionState.connected;

  BluetoothConnectionState _connectionStateFor(String remoteId) =>
      _connectionStates[_remoteKey(remoteId)] ??
      BluetoothConnectionState.disconnected;

  String _platformNameFor(String remoteId) =>
      _platformNames[_remoteKey(remoteId)] ?? '';

  static final RegExp _hex32Pattern = RegExp(r'^[0-9a-fA-F]{32}$');

  static String _remoteKey(String remoteId) {
    final stripped = remoteId.replaceAll('-', '');
    if (_hex32Pattern.hasMatch(stripped)) {
      final upper = stripped.toUpperCase();
      return '${upper.substring(0, 8)}-${upper.substring(8, 12)}-'
          '${upper.substring(12, 16)}-${upper.substring(16, 20)}-'
          '${upper.substring(20)}';
    }
    return remoteId.toUpperCase();
  }

  // ── System devices ───────────────────────────────────────────────────

  List<String> systemDevicesResult = const <String>[];
  Object? systemDevicesError;
  int systemDevicesCalls = 0;
  List<Guid>? lastSystemWithServices;

  @override
  Future<List<String>> systemDevices(List<Guid> withServices) async {
    systemDevicesCalls++;
    lastSystemWithServices = List<Guid>.of(withServices);
    final error = systemDevicesError;
    if (error != null) throw error;
    return List<String>.of(systemDevicesResult);
  }

  // ── Recorded device calls and configuration ──────────────────────────

  int connectCalls = 0;
  int disconnectCalls = 0;
  int discoverServicesCalls = 0;
  final List<String> disconnectedIds = <String>[];
  final List<Duration> connectTimeouts = <Duration>[];
  Duration? lastConnectTimeout;
  final List<String> discoverServicesRemoteIds = <String>[];

  Object? connectError;
  Object? disconnectError;
  Object? discoverServicesError;
  Object? setNotifyError;
  Object? writeError;

  FutureOr<dynamic> Function(
    FakeBleRemoteDevice device,
    Duration timeout,
  )? onConnect;
  FutureOr<dynamic> Function(FakeBleRemoteDevice device)? onDisconnect;
  FutureOr<List<FakeBleGattService>> Function(FakeBleRemoteDevice device)?
  onDiscoverServices;
  FutureOr<dynamic> Function(
    FakeBleGattCharacteristic characteristic,
    bool enable,
  )? onSetNotifyValue;
  FutureOr<dynamic> Function(
    FakeBleGattCharacteristic characteristic,
    List<int> value,
    bool withoutResponse,
  )? onWrite;
  List<FakeBleGattService> services = const <FakeBleGattService>[];
  int discoverServicesMtu = 0;
  int Function(FakeBleRemoteDevice device)? discoverServicesMtuFor;

  int setNotifyCalls = 0;
  final List<FakeNotifyRecord> notifyRecords = <FakeNotifyRecord>[];
  int writeCalls = 0;
  final List<FakeWriteRecord> writeRecords = <FakeWriteRecord>[];

  // ── Disposal ─────────────────────────────────────────────────────────

  int disposeCalls = 0;
  bool disposed = false;

  @override
  Future<void> dispose() async {
    disposeCalls++;
    if (disposed) return;
    disposed = true;
    _isScanningNow = false;
    _scanStopped = true;
    _pendingScanEvents.clear();
    for (final controller
        in List<MultiStreamController<List<ScanResult>>>.of(
          _scanSubscribers,
        )) {
      if (!controller.isClosed) unawaited(controller.close());
    }
    _scanSubscribers.clear();
    for (final key in List<String>.of(_disconnectCancels.keys)) {
      _cancelDisconnectSubscriptions(key);
    }
    _disconnectCancels.clear();
    for (final peer in List<FakeBleRemoteDevice>.of(_peers.values)) {
      peer._disposeListeners();
    }
    _connectedIds.clear();
    _connectionStates.clear();
    for (final characteristic in List<FakeBleGattCharacteristic>.of(
      _allCharacteristics,
    )) {
      characteristic.close();
    }
    _allCharacteristics.clear();
    if (!_adapterUpdates.isClosed) {
      unawaited(_adapterUpdates.close());
    }
  }

  /// Resets counters, hooks, errors and connection/scan state between tests.
  ///
  /// Streams created before a [dispose] were closed by it; the adapter stream
  /// is recreated so the next test can subscribe again. Tests normally dispose
  /// their services before calling this.
  void resetForTest() {
    supported = true;
    isSupportedCalls = 0;

    startScanCalls = 0;
    stopScanCalls = 0;
    lastStartScanTimeout = null;
    startScanTimeouts.clear();
    startScanError = null;
    stopScanError = null;
    onStartScan = null;
    onStopScan = null;
    _currentScanId = 0;
    _isScanningNow = false;
    _scanStopped = false;
    keepScanningAfterStop = false;
    _pendingScanEvents.clear();

    systemDevicesResult = const <String>[];
    systemDevicesError = null;
    systemDevicesCalls = 0;
    lastSystemWithServices = null;

    connectCalls = 0;
    disconnectCalls = 0;
    discoverServicesCalls = 0;
    disconnectedIds.clear();
    connectTimeouts.clear();
    lastConnectTimeout = null;
    discoverServicesRemoteIds.clear();
    connectError = null;
    disconnectError = null;
    discoverServicesError = null;
    setNotifyError = null;
    writeError = null;
    onConnect = null;
    onDisconnect = null;
    onDiscoverServices = null;
    onSetNotifyValue = null;
    onWrite = null;
    services = const <FakeBleGattService>[];
    discoverServicesMtu = 0;
    discoverServicesMtuFor = null;

    setNotifyCalls = 0;
    notifyRecords.clear();
    writeCalls = 0;
    writeRecords.clear();

    disposeCalls = 0;
    disposed = false;

    _connectedIds.clear();
    _connectionStates.clear();
    _platformNames.clear();
    for (final key in List<String>.of(_disconnectCancels.keys)) {
      _cancelDisconnectSubscriptions(key);
    }
    _disconnectCancels.clear();
    for (final peer in _peers.values) {
      peer._resetForTest();
    }
    for (final characteristic in List<FakeBleGattCharacteristic>.of(
      _allCharacteristics,
    )) {
      characteristic._resetForTest();
    }
    _allCharacteristics.clear();
    if (_adapterUpdates.isClosed) {
      _adapterUpdates = StreamController<BluetoothAdapterState>.broadcast();
    }
    _adapterState = _initialAdapterState;
  }
}

class FakeNotifyRecord {
  const FakeNotifyRecord({
    required this.remoteId,
    required this.serviceUuid,
    required this.characteristicUuid,
    required this.enable,
  });

  final String remoteId;
  final Guid serviceUuid;
  final Guid characteristicUuid;
  final bool enable;
}

class FakeWriteRecord {
  const FakeWriteRecord({
    required this.remoteId,
    required this.serviceUuid,
    required this.characteristicUuid,
    required this.value,
    required this.withoutResponse,
  });

  final String remoteId;
  final Guid serviceUuid;
  final Guid characteristicUuid;
  final List<int> value;
  final bool withoutResponse;
}

class FakeBleRemoteDevice implements BleRemoteDevice {
  FakeBleRemoteDevice._(this._transport, this.remoteId)
    : _key = FakeBleTransport._remoteKey(remoteId);

  final FakeBleTransport _transport;
  final String _key;

  @override
  final String remoteId;

  int _mtuNow = 0;
  bool canSendWriteWithoutResponse = true;

  /// Per-device failure overrides; when null the transport-level setting is
  /// used.
  Object? connectError;
  Object? disconnectError;
  Object? discoverServicesError;

  final List<MultiStreamController<BluetoothConnectionState>>
  _connectionListeners = <MultiStreamController<BluetoothConnectionState>>[];

  @override
  String get platformName => _transport._platformNameFor(remoteId);

  @override
  bool get isConnected => _transport._isConnected(remoteId);

  /// Current link state without subscribing to [connectionState].
  BluetoothConnectionState get connectionStateNow =>
      _transport._connectionStateFor(remoteId);

  @override
  int get mtuNow => _mtuNow;

  set mtuNow(int value) => _mtuNow = value;

  @override
  Stream<BluetoothConnectionState> get connectionState {
    return Stream<BluetoothConnectionState>.multi((controller) {
      if (_transport.disposed) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      _connectionListeners.add(controller);
      // Each subscriber first receives the current snapshot.
      controller.add(_transport._connectionStateFor(remoteId));
      controller.onCancel = () {
        _connectionListeners.remove(controller);
      };
    }, isBroadcast: true);
  }

  @override
  Future<void> connect({required Duration timeout}) async {
    if (_transport.disposed) {
      throw PlatformException(
        code: 'connect',
        message: 'transport is disposed',
        details: remoteId,
      );
    }
    _transport.connectCalls++;
    _transport.connectTimeouts.add(timeout);
    _transport.lastConnectTimeout = timeout;
    _transport._prepareConnectRequest(_key);
    final error = connectError ?? _transport.connectError;
    if (error != null) throw error;
    final hook = _transport.onConnect;
    if (hook != null) await hook(this, timeout);
  }

  @override
  Future<void> disconnect() async {
    if (_transport.disposed) return;
    _transport.disconnectCalls++;
    _transport.disconnectedIds.add(remoteId);
    final error = disconnectError ?? _transport.disconnectError;
    if (error != null) throw error;
    final hook = _transport.onDisconnect;
    if (hook != null) await hook(this);
  }

  @override
  Future<List<BleGattService>> discoverServices() async {
    if (_transport.disposed) {
      throw PlatformException(
        code: 'discoverServices',
        message: 'transport is disposed',
        details: remoteId,
      );
    }
    _transport.discoverServicesCalls++;
    _transport.discoverServicesRemoteIds.add(remoteId);
    // MTU is negotiated per connection: zero until this discovery completes.
    _mtuNow = 0;
    final error = discoverServicesError ?? _transport.discoverServicesError;
    if (error != null) throw error;
    final hook = _transport.onDiscoverServices;
    final List<FakeBleGattService> discovered = hook != null
        ? await hook(this)
        : _transport.services;
    for (final service in discovered) {
      for (final characteristic in service.characteristics) {
        if (characteristic is FakeBleGattCharacteristic) {
          characteristic._attach(_transport, remoteId, service.uuid);
        }
      }
    }
    _mtuNow =
        _transport.discoverServicesMtuFor?.call(this) ??
        _transport.discoverServicesMtu;
    return List<BleGattService>.of(discovered);
  }

  @override
  void cancelWhenDisconnected(StreamSubscription<void> subscription) {
    _transport._registerDisconnectCancellation(_key, subscription);
  }

  void _broadcastState(BluetoothConnectionState state) {
    for (final listener
        in List<MultiStreamController<BluetoothConnectionState>>.of(
          _connectionListeners,
        )) {
      if (!listener.isClosed) listener.add(state);
    }
  }

  void _resetMtu() {
    _mtuNow = 0;
  }

  void _disposeListeners() {
    _mtuNow = 0;
    for (final listener
        in List<MultiStreamController<BluetoothConnectionState>>.of(
          _connectionListeners,
        )) {
      if (!listener.isClosed) unawaited(listener.close());
    }
    _connectionListeners.clear();
  }

  void _resetForTest() {
    _mtuNow = 0;
    canSendWriteWithoutResponse = true;
    connectError = null;
    disconnectError = null;
    discoverServicesError = null;
    _connectionListeners.clear();
  }
}

class FakeBleGattService implements BleGattService {
  FakeBleGattService(this.uuid, Iterable<BleGattCharacteristic> characteristics)
    : characteristics = List<BleGattCharacteristic>.of(characteristics);

  @override
  final Guid uuid;

  @override
  final List<BleGattCharacteristic> characteristics;
}

class FakeBleGattCharacteristic implements BleGattCharacteristic {
  FakeBleGattCharacteristic(this.uuid, this.properties);

  @override
  final Guid uuid;

  @override
  final CharacteristicProperties properties;

  FakeBleTransport? _transport;
  String _remoteId = '';
  String _remoteKey = '';
  Guid? _serviceUuid;

  /// Per-characteristic failure overrides; when null the transport-level
  /// setting is used.
  Object? setNotifyError;
  Object? writeError;

  bool notifyEnabled = false;
  int setNotifyCalls = 0;
  final List<bool> setNotifyValues = <bool>[];
  int writeCalls = 0;
  final List<List<int>> writes = <List<int>>[];
  final List<bool> writeWithoutResponseFlags = <bool>[];

  final List<MultiStreamController<Uint8List>> _valueListeners =
      <MultiStreamController<Uint8List>>[];
  List<Uint8List> _pendingValues = <Uint8List>[];
  bool _captureEnabled = false;
  bool _enabling = false;
  bool _closed = false;

  /// Number of active [onValueReceived] listeners.
  int get valueListenerCount => _valueListeners.length;

  /// Number of notification values buffered for the first listener of the
  /// current notify epoch.
  int get bufferedValueCount => _pendingValues.length;

  bool get _isBlocked => _closed || (_transport?.disposed ?? false);

  @override
  Stream<Uint8List> get onValueReceived {
    return Stream<Uint8List>.multi((controller) {
      if (_isBlocked) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      _valueListeners.add(controller);
      // The first listener transitions this notify epoch to live delivery;
      // values buffered during the enable epoch flush in arrival order.
      _captureEnabled = false;
      final pending = _pendingValues;
      _pendingValues = <Uint8List>[];
      for (final value in pending) {
        if (!controller.isClosed) controller.add(value);
      }
      controller.onCancel = () {
        _valueListeners.remove(controller);
      };
    }, isBroadcast: true);
  }

  /// Pushes a notification value.
  ///
  /// Mirrors the native notification gate: values are dropped unless notify
  /// is enabled for this characteristic (including the in-flight enable epoch
  /// before `setNotifyValue(true)` returns) and the characteristic/session is
  /// live. Live listeners receive it in arrival order. With no listener
  /// attached, a value is buffered only during the current enable epoch (after
  /// [setNotifyValue]`(true)` and before the first listener attaches); values
  /// outside an enable epoch are dropped, and buffered values never replay
  /// across [setNotifyValue]`(false)`, disconnect, reconnect or dispose.
  void emitValue(List<int> value) {
    if (_isBlocked) return;
    if (!notifyEnabled && !_enabling) return;
    final copy = Uint8List.fromList(value);
    if (_valueListeners.isNotEmpty) {
      for (final listener
          in List<MultiStreamController<Uint8List>>.of(_valueListeners)) {
        if (!listener.isClosed) listener.add(copy);
      }
      return;
    }
    if (_captureEnabled) _pendingValues.add(copy);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _resetNotificationSession();
    for (final listener
        in List<MultiStreamController<Uint8List>>.of(_valueListeners)) {
      if (!listener.isClosed) unawaited(listener.close());
    }
    _valueListeners.clear();
  }

  void _attach(FakeBleTransport transport, String remoteId, Guid serviceUuid) {
    final key = FakeBleTransport._remoteKey(remoteId);
    if (!identical(_transport, transport) ||
        _remoteKey != key ||
        _serviceUuid != serviceUuid) {
      _resetNotificationSession();
    }
    _transport = transport;
    _remoteId = remoteId;
    _remoteKey = key;
    _serviceUuid = serviceUuid;
    transport._registerCharacteristic(this);
  }

  void _beginEnableEpoch() {
    _pendingValues = <Uint8List>[];
    _captureEnabled = _valueListeners.isEmpty;
    _enabling = true;
  }

  void _resetNotificationSession() {
    _pendingValues = <Uint8List>[];
    _captureEnabled = false;
    _enabling = false;
    notifyEnabled = false;
  }

  void _resetForTest() {
    _transport = null;
    _remoteId = '';
    _remoteKey = '';
    _serviceUuid = null;
    setNotifyError = null;
    writeError = null;
    notifyEnabled = false;
    setNotifyCalls = 0;
    setNotifyValues.clear();
    writeCalls = 0;
    writes.clear();
    writeWithoutResponseFlags.clear();
    _resetNotificationSession();
    _valueListeners.clear();
    _closed = false;
  }

  @override
  Future<void> setNotifyValue(bool enable) async {
    if (_isBlocked) {
      throw PlatformException(
        code: 'setNotifyValue',
        message: 'characteristic is disposed',
        details: _remoteId,
      );
    }
    setNotifyCalls++;
    setNotifyValues.add(enable);
    final transport = _transport;
    transport?.setNotifyCalls++;
    transport?.notifyRecords.add(
      FakeNotifyRecord(
        remoteId: _remoteId,
        serviceUuid: _serviceUuid ?? Guid(''),
        characteristicUuid: uuid,
        enable: enable,
      ),
    );
    if (enable) {
      _beginEnableEpoch();
    } else {
      _resetNotificationSession();
    }
    final error = setNotifyError ?? transport?.setNotifyError;
    if (error != null) {
      _resetNotificationSession();
      throw error;
    }
    final hook = transport?.onSetNotifyValue;
    try {
      if (hook != null) await hook(this, enable);
    } catch (_) {
      _resetNotificationSession();
      rethrow;
    }
    notifyEnabled = enable;
    _enabling = false;
    if (!enable) _resetNotificationSession();
  }

  @override
  Future<void> write(List<int> value, {bool withoutResponse = false}) async {
    if (_isBlocked) {
      throw PlatformException(
        code: 'writeCharacteristic',
        message: 'characteristic is disposed',
        details: _remoteId,
      );
    }
    writeCalls++;
    final copy = List<int>.from(value);
    writes.add(copy);
    writeWithoutResponseFlags.add(withoutResponse);
    final transport = _transport;
    transport?.writeCalls++;
    transport?.writeRecords.add(
      FakeWriteRecord(
        remoteId: _remoteId,
        serviceUuid: _serviceUuid ?? Guid(''),
        characteristicUuid: uuid,
        value: List<int>.from(copy),
        withoutResponse: withoutResponse,
      ),
    );
    final error = writeError ?? transport?.writeError;
    if (error != null) throw error;
    final hook = transport?.onWrite;
    if (hook != null) await hook(this, List<int>.from(copy), withoutResponse);
  }
}
