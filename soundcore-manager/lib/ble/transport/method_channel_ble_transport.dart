import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/services.dart';

import '../ble_types.dart';
import 'ble_transport.dart';

/// Production [BleTransport] over the native CoreBluetooth layer:
/// `soundcore/ble` (MethodChannel) + `soundcore/ble/notifications`
/// (EventChannel).
///
/// Construction is side-effect free: no handler is registered, no channel is
/// touched and no timer is created. Activation happens lazily on the first
/// event subscription or event-producing operation: the method-call handler
/// is installed, the notification stream is activated (`listen`), `subscribe`
/// and `getAdapterState` are issued. Pushes arriving while that handshake is
/// still in flight are queued and applied in order afterwards, and the first
/// adapter-state snapshot is delivered before any queued change.
class MethodChannelBleTransport implements BleTransport {
  MethodChannelBleTransport();

  static const String methodChannelName = 'soundcore/ble';
  static const String notificationChannelName = 'soundcore/ble/notifications';

  static const int _operationTimeoutMs = 15000;
  static const MethodCodec _codec = StandardMethodCodec();

  final MethodChannel _methodChannel = const MethodChannel(methodChannelName);
  final MethodChannel _notificationChannel =
      const MethodChannel(notificationChannelName);

  bool _activated = false;
  bool _initialized = false;
  bool _disposed = false;
  bool _bindingUnavailable = false;
  bool _platformUnavailable = false;
  Future<void>? _disposeFuture;
  Completer<void>? _initCompleter;

  // ── Adapter state ────────────────────────────────────────────────────

  BluetoothAdapterState _adapterStateNow = BluetoothAdapterState.unknown;
  final List<_AdapterSubscriber> _adapterSubscribers = <_AdapterSubscriber>[];

  // ── Events queued while the initial handshake is in flight ──────────

  final List<_PendingEvent> _pendingEvents = <_PendingEvent>[];

  // ── Scanning ─────────────────────────────────────────────────────────

  bool _isScanningNow = false;
  int? _currentScanId;
  final List<List<ScanResult>> _pendingScanEvents = <List<ScanResult>>[];
  final List<MultiStreamController<List<ScanResult>>> _scanSubscribers =
      <MultiStreamController<List<ScanResult>>>[];

  // ── Connections, peers and GATT characteristics ─────────────────────

  /// Normalized remote id -> raw remote id, insertion ordered.
  final LinkedHashMap<String, String> _connectedIds =
      LinkedHashMap<String, String>();
  final Map<String, BluetoothConnectionState> _connectionStates =
      <String, BluetoothConnectionState>{};
  final Map<String, String> _platformNames = <String, String>{};
  final Map<String, _MethodChannelBleRemoteDevice> _peers =
      <String, _MethodChannelBleRemoteDevice>{};
  final Map<String, List<_MethodChannelBleCharacteristic>>
  _characteristicIndex = <String, List<_MethodChannelBleCharacteristic>>{};
  final Set<_MethodChannelBleCharacteristic> _allCharacteristics =
      <_MethodChannelBleCharacteristic>{};
  final Map<String, List<StreamSubscription<void>>>
  _disconnectCancellations = <String, List<StreamSubscription<void>>>{};

  // ── BleTransport: adapter ────────────────────────────────────────────

  @override
  Stream<BluetoothAdapterState> get adapterState {
    return Stream<BluetoothAdapterState>.multi((controller) {
      if (_disposed) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      _activate();
      if (_initialized && _platformUnavailable) {
        // No native channel exists: deliver the initial snapshot and finish
        // the stream so readiness waiters fail fast instead of waiting for a
        // state update that can never arrive.
        final subscriber = _AdapterSubscriber(controller);
        subscriber.sendInitial(_adapterStateNow);
        subscriber.dispose();
        return;
      }
      final subscriber = _AdapterSubscriber(controller);
      _adapterSubscribers.add(subscriber);
      if (_initialized) {
        subscriber.sendInitial(_adapterStateNow);
      }
      controller.onCancel = () {
        _adapterSubscribers.remove(subscriber);
      };
    }, isBroadcast: true);
  }

  @override
  BluetoothAdapterState get adapterStateNow => _adapterStateNow;

  @override
  Future<bool> isSupported() async {
    // The native CoreBluetooth layer ships inside the macOS app. This probe is
    // purely local and never wakes the channel.
    return Platform.isMacOS;
  }

  // ── BleTransport: scanning ───────────────────────────────────────────

  @override
  bool get isScanningNow => _isScanningNow;

  @override
  Future<void> startScan({Duration? timeout}) async {
    if (_disposed) return;
    await _ensureActivatedReady();
    if (_disposed) return;
    _pendingScanEvents.clear();
    _currentScanId = null;
    _isScanningNow = false;
    try {
      await _invokeOp(
        op: 'startScan',
        method: 'startScan',
        arguments: <String, Object?>{
          'timeout_ms': timeout?.inMilliseconds,
          'allow_duplicates': true,
        },
      );
      if (!_disposed) _isScanningNow = true;
    } on PlatformException {
      _isScanningNow = false;
      rethrow;
    }
  }

  @override
  Future<void> stopScan() async {
    if (_disposed) return;
    if (!_activated && !_isScanningNow) {
      _isScanningNow = false;
      _pendingScanEvents.clear();
      return;
    }
    _activate();
    try {
      await _invokeRaw<dynamic>('stopScan');
      _isScanningNow = false;
    } on MissingPluginException {
      // No native handler present (host tests): nothing is scanning.
      _isScanningNow = false;
    } on PlatformException catch (error) {
      throw PlatformException(
        code: error.code,
        message: error.message ?? 'stopScan failed',
        details: error.details,
      );
    }
    _pendingScanEvents.clear();
  }

  @override
  Stream<List<ScanResult>> get onScanResults {
    return Stream<List<ScanResult>>.multi((controller) {
      if (_disposed) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      _activate();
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

  // ── BleTransport: devices ────────────────────────────────────────────

  @override
  List<String> get connectedRemoteIds =>
      List<String>.unmodifiable(_connectedIds.values);

  @override
  Future<List<String>> systemDevices(List<Guid> withServices) async {
    await _ensureActivatedReady();
    if (_disposed) return <String>[];
    final raw = await _invokeOp(
      op: 'getSystemDevices',
      method: 'getSystemDevices',
      arguments: <String, Object?>{
        'with_services': withServices.map((g) => g.str128).toList(),
      },
    );
    if (raw is! Map) return <String>[];
    final devices = raw['devices'];
    if (devices is! List) return <String>[];
    final result = <String>[];
    for (final entry in devices) {
      if (entry is! Map) continue;
      final remoteRaw = entry['remote_id'];
      if (remoteRaw is! String || remoteRaw.isEmpty) continue;
      final nameRaw = entry['platform_name'];
      if (nameRaw is String && nameRaw.isNotEmpty) {
        _platformNames[_remoteKey(remoteRaw)] = nameRaw;
      }
      result.add(remoteRaw);
    }
    return result;
  }

  @override
  BleRemoteDevice peer(String remoteId) {
    return _peers.putIfAbsent(
      remoteId,
      () => _MethodChannelBleRemoteDevice(this, remoteId),
    );
  }

  // ── BleTransport: disposal ───────────────────────────────────────────

  @override
  Future<void> dispose() {
    return _disposeFuture ??= _doDispose();
  }

  Future<void> _doDispose() async {
    _disposed = true;
    _isScanningNow = false;
    _currentScanId = null;
    _pendingEvents.clear();
    _pendingScanEvents.clear();
    for (final subscriber in List<_AdapterSubscriber>.of(_adapterSubscribers)) {
      subscriber.dispose();
    }
    _adapterSubscribers.clear();
    for (final controller
        in List<MultiStreamController<List<ScanResult>>>.of(_scanSubscribers)) {
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
    }
    _scanSubscribers.clear();
    for (final peer in List<_MethodChannelBleRemoteDevice>.of(_peers.values)) {
      peer._dispose();
    }
    for (final characteristic
        in List<_MethodChannelBleCharacteristic>.of(_allCharacteristics)) {
      characteristic._dispose();
    }
    _allCharacteristics.clear();
    _characteristicIndex.clear();
    final disconnectSubscriptions = _disconnectCancellations.values
        .expand((subscriptions) => subscriptions)
        .toList();
    _disconnectCancellations.clear();
    for (final subscription in disconnectSubscriptions) {
      _cancelSubscription(subscription);
    }
    _connectedIds.clear();
    _connectionStates.clear();

    final initCompleter = _initCompleter;
    if (initCompleter != null && !initCompleter.isCompleted) {
      initCompleter.complete();
    }
    if (!_activated) return;

    // Detach inbound handlers before emitting `unsubscribe`/`cancel` so late
    // platform pushes cannot reach a disposed transport.
    if (_hasBinding()) {
      try {
        _methodChannel.setMethodCallHandler(null);
      } catch (_) {}
      try {
        ServicesBinding.instance.defaultBinaryMessenger.setMessageHandler(
          notificationChannelName,
          null,
        );
      } catch (_) {}
    }
    try {
      await _invokeRaw<dynamic>('unsubscribe');
    } on MissingPluginException {
      // No native handler present.
    } on PlatformException {
      // Unsubscribe is best effort during disposal.
    } catch (_) {}
    try {
      await _notificationChannel.invokeMethod<void>('cancel');
    } on MissingPluginException {
      // No native handler present.
    } catch (_) {}
  }

  // ── Activation and initial handshake ─────────────────────────────────

  bool _hasBinding() {
    try {
      ServicesBinding.instance;
      return true;
    } catch (_) {
      return false;
    }
  }

  void _activate() {
    if (_disposed || _activated || _bindingUnavailable) return;
    if (!_hasBinding()) {
      // Host tests may construct a default BleService without initializing a
      // Flutter binding. Stay completely inert in that case.
      _bindingUnavailable = true;
      _platformUnavailable = true;
      _finishInitialization();
      return;
    }
    _activated = true;
    _initCompleter = Completer<void>();
    try {
      _methodChannel.setMethodCallHandler(_handlePlatformCall);
      ServicesBinding.instance.defaultBinaryMessenger.setMessageHandler(
        notificationChannelName,
        _handleNotificationMessage,
      );
    } catch (_) {
      _activated = false;
      _bindingUnavailable = true;
      _platformUnavailable = true;
      _finishInitialization();
      return;
    }
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      // 1. Activate the EventChannel listener so notifications emitted by the
      //    native side after `subscribe` are delivered.
      try {
        await _notificationChannel.invokeMethod<void>('listen');
      } on MissingPluginException {
        // No native listener (host tests).
      } catch (_) {
        // A non-fatal activation failure: the state channel still works.
      }
      if (_disposed) {
        _completeInitializationCompleter();
        return;
      }

      // 2. Subscribe so native replays the current adapter/connection/scan
      //    state after the reply.
      try {
        await _methodChannel.invokeMethod<dynamic>('subscribe');
      } on MissingPluginException {
        _platformUnavailable = true;
      } catch (_) {}
      if (_disposed) {
        _completeInitializationCompleter();
        return;
      }

      // 3. Fetch the initial adapter state snapshot.
      final pendingBeforeSnapshot = _pendingEvents.length;
      BluetoothAdapterState? snapshot;
      try {
        final reply = await _methodChannel.invokeMethod<dynamic>(
          'getAdapterState',
        );
        snapshot = _parseAdapterStateReply(reply);
      } on MissingPluginException {
        _platformUnavailable = true;
      } catch (_) {}
      if (_disposed) {
        _completeInitializationCompleter();
        return;
      }
      if (snapshot != null) _adapterStateNow = snapshot;
      // Only a non-unknown snapshot is authoritative over adapter pushes that
      // raced `getAdapterState`. When `getAdapterState` returns `unknown`
      // (CoreBluetooth still booting), drop only adapter pushes queued before
      // `getAdapterState` was invoked so a real `unknown -> on` transition
      // pushed afterwards is never lost.
      final int dropAdapterPushesBefore;
      if (snapshot == null) {
        dropAdapterPushesBefore = 0;
      } else if (snapshot == BluetoothAdapterState.unknown) {
        dropAdapterPushesBefore = pendingBeforeSnapshot;
      } else {
        dropAdapterPushesBefore = _pendingEvents.length;
      }
      _finishInitialization(dropAdapterPushesBefore: dropAdapterPushesBefore);
    } catch (_) {
      if (_disposed) {
        _completeInitializationCompleter();
      } else {
        _finishInitialization();
      }
    }
  }

  /// Marks the handshake complete, emits the current adapter snapshot to every
  /// waiting subscriber, then applies queued pushes in arrival order. Queued
  /// adapter-state pushes strictly before [dropAdapterPushesBefore] are skipped
  /// because the `getAdapterState` snapshot is authoritative over them; later
  /// transitions and all non-adapter pushes still apply in order.
  void _finishInitialization({int dropAdapterPushesBefore = 0}) {
    if (_initialized) {
      _completeInitializationCompleter();
      return;
    }
    _initialized = true;
    for (final subscriber in List<_AdapterSubscriber>.of(_adapterSubscribers)) {
      subscriber.sendInitial(_adapterStateNow);
    }
    final pending = List<_PendingEvent>.of(_pendingEvents);
    _pendingEvents.clear();
    for (var i = 0; i < pending.length; i++) {
      final event = pending[i];
      if (i < dropAdapterPushesBefore &&
          event is _PendingMethodCall &&
          event.call.method == 'adapterStateChanged') {
        continue;
      }
      _applyPendingEvent(event);
    }
    if (_platformUnavailable) {
      for (final subscriber
          in List<_AdapterSubscriber>.of(_adapterSubscribers)) {
        subscriber.dispose();
      }
      _adapterSubscribers.clear();
    }
    _completeInitializationCompleter();
  }

  void _completeInitializationCompleter() {
    final completer = _initCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  Future<void> _ensureActivatedReady() async {
    if (_disposed) return;
    _activate();
    if (_initialized) return;
    final future = _initCompleter?.future;
    if (future != null) await future;
  }

  // ── Platform method calls and error mapping ──────────────────────────

  Future<T?> _invokeRaw<T>(String method, [Object? arguments]) async {
    if (!_hasBinding()) {
      throw MissingPluginException('No Flutter binding for $method');
    }
    return _methodChannel.invokeMethod<T>(method, arguments);
  }

  void _requireNotDisposed(String op, String? remoteId) {
    if (_disposed) {
      throw PlatformException(
        code: op,
        message: 'transport is disposed',
        details: remoteId,
      );
    }
  }

  void _cancelSubscription(StreamSubscription<void> subscription) {
    try {
      unawaited(
        subscription.cancel().then<void>((_) {}, onError: (Object _) {}),
      );
    } catch (_) {}
  }

  Future<dynamic> _invokeOp({
    required String op,
    required String method,
    String? remoteId,
    Object? arguments,
    bool absorbMissingPlugin = false,
  }) async {
    _requireNotDisposed(op, remoteId);
    try {
      final result = await _invokeRaw<dynamic>(method, arguments);
      _requireNotDisposed(op, remoteId);
      return result;
    } on MissingPluginException catch (error) {
      if (absorbMissingPlugin) return null;
      throw PlatformException(
        code: op,
        message: error.message ?? 'MissingPluginException',
        details: remoteId,
      );
    } on PlatformException catch (error) {
      throw PlatformException(
        code: error.code,
        message: error.message ?? error.code,
        details: error.details ?? remoteId,
      );
    }
  }

  // ── Native -> Dart pushes ────────────────────────────────────────────

  Future<dynamic> _handlePlatformCall(MethodCall call) async {
    if (_disposed) return null;
    if (!_initialized) {
      _pendingEvents.add(_PendingMethodCall(call));
      return null;
    }
    _applyPush(call);
    return null;
  }

  void _applyPendingEvent(_PendingEvent event) {
    if (event is _PendingMethodCall) {
      _applyPush(event.call);
    } else if (event is _PendingNotificationEntries) {
      _deliverNotificationEntries(event.entries);
    }
  }

  void _applyPush(MethodCall call) {
    switch (call.method) {
      case 'adapterStateChanged':
        final state = _parseAdapterStateArguments(call.arguments);
        if (state != null) _setAdapterState(state);
      case 'scanStateChanged':
        _handleScanStateChanged(call.arguments);
      case 'scanResult':
        _handleScanResult(call.arguments);
      case 'connectionStateChanged':
        _handleConnectionStateChanged(call.arguments);
      default:
        break;
    }
  }

  BluetoothAdapterState? _parseAdapterStateString(Object? raw) {
    if (raw is! String) return null;
    for (final state in BluetoothAdapterState.values) {
      if (state.name == raw) return state;
    }
    return null;
  }

  BluetoothAdapterState? _parseAdapterStateReply(Object? reply) {
    if (reply is Map) return _parseAdapterStateString(reply['state']);
    return null;
  }

  BluetoothAdapterState? _parseAdapterStateArguments(Object? arguments) {
    if (arguments is Map) return _parseAdapterStateString(arguments['state']);
    return null;
  }

  void _setAdapterState(BluetoothAdapterState state) {
    if (_adapterStateNow == state) return;
    _adapterStateNow = state;
    for (final subscriber in List<_AdapterSubscriber>.of(_adapterSubscribers)) {
      subscriber.sendChange(state);
    }
  }

  // ── Scanning pushes ──────────────────────────────────────────────────

  void _handleScanStateChanged(Object? arguments) {
    if (arguments is! Map) return;
    final scanning = arguments['is_scanning'] == true;
    final scanId = _asInt(arguments['scan_id']);
    if (scanning) {
      if (_currentScanId != scanId) _pendingScanEvents.clear();
      _currentScanId = scanId;
      _isScanningNow = true;
    } else {
      _isScanningNow = false;
      if (scanId != null) _currentScanId = scanId;
      _pendingScanEvents.clear();
    }
  }

  void _handleScanResult(Object? arguments) {
    if (!_isScanningNow) return;
    if (arguments is! Map) return;
    final scanId = _asInt(arguments['scan_id']);
    final currentId = _currentScanId;
    if (scanId == null || currentId == null || scanId != currentId) return;
    final advertisement = arguments['advertisement'];
    if (advertisement is! Map) return;
    final result = _parseScanResult(advertisement);
    if (result == null) return;
    _emitScanEvent(<ScanResult>[result]);
  }

  ScanResult? _parseScanResult(Map<Object?, Object?> advertisement) {
    final remoteRaw = advertisement['remote_id'];
    if (remoteRaw is! String || remoteRaw.isEmpty) return null;
    final platformNameRaw = advertisement['platform_name'];
    final platformName = platformNameRaw is String ? platformNameRaw : '';
    final advNameRaw = advertisement['adv_name'];
    final advName = advNameRaw is String ? advNameRaw : '';
    final connectable = advertisement['connectable'] == true;
    final rssi = _asInt(advertisement['rssi']) ?? 0;
    final txPowerLevel = _asInt(advertisement['tx_power_level']);

    final manufacturerData = <int, List<int>>{};
    final mfgBytes = _bytesOf(advertisement['manufacturer_data']);
    if (mfgBytes != null && mfgBytes.length >= 2) {
      final companyId = mfgBytes[0] | (mfgBytes[1] << 8);
      manufacturerData[companyId] = mfgBytes.sublist(2);
    }

    final serviceUuids = <Guid>[];
    final serviceUuidsRaw = advertisement['service_uuids'];
    if (serviceUuidsRaw is List) {
      for (final raw in serviceUuidsRaw) {
        if (raw is! String) continue;
        try {
          serviceUuids.add(Guid(raw));
        } catch (_) {}
      }
    }

    final serviceData = <Guid, List<int>>{};
    final serviceDataRaw = advertisement['service_data'];
    if (serviceDataRaw is Map) {
      for (final entry in serviceDataRaw.entries) {
        final keyRaw = entry.key;
        if (keyRaw is! String) continue;
        final bytes = _bytesOf(entry.value);
        if (bytes == null) continue;
        try {
          serviceData[Guid(keyRaw)] = bytes;
        } catch (_) {}
      }
    }

    if (platformName.isNotEmpty) {
      _platformNames[_remoteKey(remoteRaw)] = platformName;
    }

    return ScanResult(
      remoteId: remoteRaw,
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
      timeStamp: DateTime.now(),
    );
  }

  void _emitScanEvent(List<ScanResult> event) {
    if (_scanSubscribers.isNotEmpty) {
      for (final controller
          in List<MultiStreamController<List<ScanResult>>>.of(_scanSubscribers)) {
        if (!controller.isClosed) controller.add(event);
      }
      return;
    }
    _pendingScanEvents.add(event);
    if (_pendingScanEvents.length > 1024) {
      _pendingScanEvents.removeAt(0);
    }
  }

  // ── Connection pushes ────────────────────────────────────────────────

  void _handleConnectionStateChanged(Object? arguments) {
    if (arguments is! Map) return;
    final remoteRaw = arguments['remote_id'];
    final stateRaw = arguments['state'];
    if (remoteRaw is! String || stateRaw is! String) return;
    final BluetoothConnectionState state;
    switch (stateRaw) {
      case 'connected':
        state = BluetoothConnectionState.connected;
      case 'disconnected':
        state = BluetoothConnectionState.disconnected;
      default:
        return;
    }

    final key = _remoteKey(remoteRaw);
    final previous = _connectionStates[key];
    final changed = previous != state;
    _connectionStates[key] = state;
    if (state == BluetoothConnectionState.connected) {
      _connectedIds[key] = remoteRaw;
    } else {
      _connectedIds.remove(key);
    }

    if (changed) {
      // Buffered values and negotiated MTU never cross a connection boundary.
      // A duplicate push for the state we are already in carries no boundary.
      _resetNotificationsForRemote(key);
      for (final peer in _peers.values) {
        if (peer._key != key) continue;
        peer._resetMtu();
        peer._broadcastState(state);
      }
    }

    if (state == BluetoothConnectionState.disconnected) {
      final subscriptions = _disconnectCancellations.remove(key);
      if (subscriptions != null) {
        for (final subscription in subscriptions) {
          _cancelSubscription(subscription);
        }
      }
    }
  }

  /// Starts a new connect attempt for [key]. A previous attempt's terminal
  /// `disconnected` push must read as a state change even when the cached
  /// state is already disconnected, so the next `connectionStateChanged`
  /// disconnect reaches the fresh link-up waiter.
  void _prepareConnectRequest(String key) {
    if (_connectionStates[key] != BluetoothConnectionState.connected) {
      _connectionStates.remove(key);
    }
  }

  bool _isRemoteConnected(String key) =>
      _connectionStates[key] == BluetoothConnectionState.connected;

  BluetoothConnectionState _connectionStateFor(String key) =>
      _connectionStates[key] ?? BluetoothConnectionState.disconnected;

  String _platformNameFor(String remoteId) =>
      _platformNames[_remoteKey(remoteId)] ?? '';

  void _registerDisconnectCancellation(
    String remoteId,
    StreamSubscription<void> subscription,
  ) {
    final key = _remoteKey(remoteId);
    if (_disposed || !_isRemoteConnected(key)) {
      // The link is already down (or was never up): there is no future
      // disconnect event to wait for, so cancel immediately.
      _cancelSubscription(subscription);
      return;
    }
    _disconnectCancellations
        .putIfAbsent(key, () => <StreamSubscription<void>>[])
        .add(subscription);
  }

  void _resetNotificationsForRemote(String key) {
    final prefix = '$key|';
    for (final entry in _characteristicIndex.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      for (final characteristic in entry.value) {
        characteristic._resetSession();
      }
    }
  }

  // ── GATT discovery ───────────────────────────────────────────────────

  ({List<BleGattService> services, int mtu}) _parseDiscoveredServices(
    String remoteId,
    Object? raw,
  ) {
    _requireNotDisposed('discoverServices', remoteId);
    if (raw is! Map) {
      throw PlatformException(
        code: 'discoverServices',
        message: 'invalid discoverServices response',
        details: remoteId,
      );
    }
    final mtu = _asInt(raw['mtu']) ?? 0;
    final services = <BleGattService>[];
    final registered = <_MethodChannelBleCharacteristic>[];
    final servicesRaw = raw['services'];
    if (servicesRaw is List) {
      for (final serviceRaw in servicesRaw) {
        if (serviceRaw is! Map) continue;
        final primaryRaw = serviceRaw['primary'];
        if (primaryRaw is bool && !primaryRaw) continue;
        final uuidRaw = serviceRaw['uuid'];
        if (uuidRaw is! String) continue;
        final Guid serviceUuid;
        try {
          serviceUuid = Guid(uuidRaw);
        } catch (_) {
          continue;
        }
        final characteristics = <BleGattCharacteristic>[];
        final characteristicsRaw = serviceRaw['characteristics'];
        if (characteristicsRaw is List) {
          for (final characteristicRaw in characteristicsRaw) {
            if (characteristicRaw is! Map) continue;
            final characteristicUuidRaw = characteristicRaw['uuid'];
            if (characteristicUuidRaw is! String) continue;
            final Guid characteristicUuid;
            try {
              characteristicUuid = Guid(characteristicUuidRaw);
            } catch (_) {
              continue;
            }
            final propertiesRaw = characteristicRaw['properties'];
            final properties = CharacteristicProperties(
              read: propertiesRaw is Map && propertiesRaw['read'] == true,
              write: propertiesRaw is Map && propertiesRaw['write'] == true,
              writeWithoutResponse:
                  propertiesRaw is Map &&
                  propertiesRaw['write_without_response'] == true,
              notify: propertiesRaw is Map && propertiesRaw['notify'] == true,
              indicate:
                  propertiesRaw is Map && propertiesRaw['indicate'] == true,
            );
            final characteristic = _MethodChannelBleCharacteristic(
              transport: this,
              remoteId: remoteId,
              serviceUuid: serviceUuid,
              characteristicUuid: characteristicUuid,
              properties: properties,
            );
            characteristics.add(characteristic);
            registered.add(characteristic);
          }
        }
        services.add(
          _MethodChannelBleGattService(serviceUuid, characteristics),
        );
      }
    }

    // Replacing the tree starts a new characteristic session for this remote.
    _removeRegistrationsForRemote(_remoteKey(remoteId));
    for (final characteristic in registered) {
      _allCharacteristics.add(characteristic);
      _characteristicIndex
          .putIfAbsent(
            characteristic._key,
            () => <_MethodChannelBleCharacteristic>[],
          )
          .add(characteristic);
    }
    return (services: services, mtu: mtu);
  }

  void _removeRegistrationsForRemote(String key) {
    final prefix = '$key|';
    final keys = _characteristicIndex.keys
        .where((indexKey) => indexKey.startsWith(prefix))
        .toList();
    final removed = <_MethodChannelBleCharacteristic>[];
    for (final indexKey in keys) {
      final characteristics = _characteristicIndex.remove(indexKey);
      if (characteristics == null) continue;
      removed.addAll(characteristics);
    }
    for (final characteristic in removed) {
      _allCharacteristics.remove(characteristic);
      characteristic._dispose();
    }
  }

  // ── Notification data plane ──────────────────────────────────────────

  Future<ByteData?> _handleNotificationMessage(ByteData? message) async {
    if (message == null || _disposed) return null;
    Object? decoded;
    try {
      decoded = _codec.decodeEnvelope(message);
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
    final entries = _parseNotificationBatch(decoded);
    if (entries.isEmpty) return null;
    if (!_initialized) {
      _pendingEvents.add(_PendingNotificationEntries(entries));
    } else {
      _deliverNotificationEntries(entries);
    }
    return null;
  }

  List<_NotificationEntry> _parseNotificationBatch(Object? payload) {
    if (payload is! List) return const <_NotificationEntry>[];
    final entries = <_NotificationEntry>[];
    for (final raw in payload) {
      if (raw is! Map) continue;
      final remoteId = raw['remote_id'];
      final serviceUuid = raw['service_uuid'];
      final characteristicUuid = raw['characteristic_uuid'];
      if (remoteId is! String ||
          serviceUuid is! String ||
          characteristicUuid is! String) {
        continue;
      }
      final valueRaw = raw['value'];
      final Uint8List value;
      if (valueRaw is Uint8List) {
        value = valueRaw;
      } else if (valueRaw is List<int>) {
        value = Uint8List.fromList(valueRaw);
      } else if (valueRaw is ByteData) {
        value = valueRaw.buffer.asUint8List(
          valueRaw.offsetInBytes,
          valueRaw.lengthInBytes,
        );
      } else {
        continue;
      }
      entries.add(
        _NotificationEntry(
          remoteId: remoteId,
          serviceUuid: serviceUuid,
          characteristicUuid: characteristicUuid,
          value: value,
        ),
      );
    }
    return entries;
  }

  void _deliverNotificationEntries(List<_NotificationEntry> entries) {
    if (_disposed) return;
    for (final entry in entries) {
      final key = _characteristicKey(
        entry.remoteId,
        entry.serviceUuid,
        entry.characteristicUuid,
      );
      final characteristics = _characteristicIndex[key];
      if (characteristics == null || characteristics.isEmpty) continue;
      for (final characteristic
          in List<_MethodChannelBleCharacteristic>.of(characteristics)) {
        characteristic._deliverValue(entry.value);
      }
    }
  }

  static String _characteristicKey(
    String remoteId,
    String serviceUuid,
    String characteristicUuid,
  ) {
    return '${_remoteKey(remoteId)}|${_uuidKey(serviceUuid)}|'
        '${_uuidKey(characteristicUuid)}';
  }

  static String _uuidKey(String raw) {
    try {
      return Guid(raw).str128;
    } catch (_) {
      return raw.toLowerCase();
    }
  }

  static final RegExp _hex32Pattern = RegExp(r'^[0-9a-fA-F]{32}$');

  /// Canonical remote identifier matching the native layer: 32 hex digits
  /// (hyphens stripped) become upper-case `8-4-4-4-12`; non-UUID identifiers
  /// used by tests fall back to upper case.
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

  static int? _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return null;
  }

  static List<int>? _bytesOf(Object? raw) {
    if (raw is Uint8List) return raw.toList(growable: false);
    if (raw is List<int>) return List<int>.from(raw);
    if (raw is ByteData) {
      return raw.buffer
          .asUint8List(raw.offsetInBytes, raw.lengthInBytes)
          .toList(growable: false);
    }
    return null;
  }
}

/// One subscriber of [MethodChannelBleTransport.adapterState].
class _AdapterSubscriber {
  _AdapterSubscriber(this.controller);

  final MultiStreamController<BluetoothAdapterState> controller;
  bool _initialSent = false;
  BluetoothAdapterState? _last;

  void sendInitial(BluetoothAdapterState state) {
    if (_initialSent) return;
    _initialSent = true;
    _last = state;
    if (!controller.isClosed) controller.add(state);
  }

  void sendChange(BluetoothAdapterState state) {
    if (!_initialSent) {
      sendInitial(state);
      return;
    }
    if (_last == state) return;
    _last = state;
    if (!controller.isClosed) controller.add(state);
  }

  void dispose() {
    if (!controller.isClosed) {
      unawaited(controller.close());
    }
  }
}

sealed class _PendingEvent {}

final class _PendingMethodCall extends _PendingEvent {
  _PendingMethodCall(this.call);
  final MethodCall call;
}

final class _PendingNotificationEntries extends _PendingEvent {
  _PendingNotificationEntries(this.entries);
  final List<_NotificationEntry> entries;
}

class _NotificationEntry {
  const _NotificationEntry({
    required this.remoteId,
    required this.serviceUuid,
    required this.characteristicUuid,
    required this.value,
  });

  final String remoteId;
  final String serviceUuid;
  final String characteristicUuid;
  final Uint8List value;
}

class _MethodChannelBleGattService implements BleGattService {
  _MethodChannelBleGattService(this.uuid, this.characteristics);

  @override
  final Guid uuid;

  @override
  final List<BleGattCharacteristic> characteristics;
}

class _MethodChannelBleRemoteDevice implements BleRemoteDevice {
  _MethodChannelBleRemoteDevice(this._transport, this.remoteId)
    : _key = MethodChannelBleTransport._remoteKey(remoteId);

  final MethodChannelBleTransport _transport;

  @override
  final String remoteId;
  final String _key;

  int _mtuNow = 0;
  final List<MultiStreamController<BluetoothConnectionState>>
  _connectionListeners = <MultiStreamController<BluetoothConnectionState>>[];

  @override
  String get platformName => _transport._platformNameFor(remoteId);

  @override
  bool get isConnected => _transport._isRemoteConnected(_key);

  @override
  int get mtuNow => _mtuNow;

  @override
  Stream<BluetoothConnectionState> get connectionState {
    return Stream<BluetoothConnectionState>.multi((controller) {
      if (_transport._disposed) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      _transport._activate();
      _connectionListeners.add(controller);
      controller.add(_transport._connectionStateFor(_key));
      controller.onCancel = () {
        _connectionListeners.remove(controller);
      };
    }, isBroadcast: true);
  }

  @override
  Future<void> connect({required Duration timeout}) async {
    await _transport._ensureActivatedReady();
    _transport._requireNotDisposed('connect', remoteId);
    _transport._prepareConnectRequest(_key);
    await _transport._invokeOp(
      op: 'connect',
      method: 'connect',
      remoteId: remoteId,
      arguments: <String, Object?>{
        'remote_id': remoteId,
        'timeout_ms': timeout.inMilliseconds,
      },
    );
  }

  @override
  Future<void> disconnect() async {
    if (_transport._disposed) return;
    _transport._activate();
    try {
      await _transport._invokeRaw<dynamic>('disconnect', <String, Object?>{
        'remote_id': remoteId,
      });
    } on MissingPluginException {
      // No native handler present (host tests).
    } on PlatformException catch (error) {
      throw PlatformException(
        code: error.code,
        message: error.message ?? 'disconnect failed',
        details: error.details ?? remoteId,
      );
    }
  }

  @override
  Future<List<BleGattService>> discoverServices() async {
    await _transport._ensureActivatedReady();
    _transport._requireNotDisposed('discoverServices', remoteId);
    // MTU is negotiated per connection: zero until this discovery completes.
    _mtuNow = 0;
    final raw = await _transport._invokeOp(
      op: 'discoverServices',
      method: 'discoverServices',
      remoteId: remoteId,
      arguments: <String, Object?>{
        'remote_id': remoteId,
        'timeout_ms': MethodChannelBleTransport._operationTimeoutMs,
      },
    );
    _transport._requireNotDisposed('discoverServices', remoteId);
    final parsed = _transport._parseDiscoveredServices(remoteId, raw);
    _mtuNow = parsed.mtu;
    return parsed.services;
  }

  @override
  void cancelWhenDisconnected(StreamSubscription<void> subscription) {
    _transport._registerDisconnectCancellation(remoteId, subscription);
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

  void _dispose() {
    _mtuNow = 0;
    for (final listener
        in List<MultiStreamController<BluetoothConnectionState>>.of(
          _connectionListeners,
        )) {
      if (!listener.isClosed) unawaited(listener.close());
    }
    _connectionListeners.clear();
  }
}

class _MethodChannelBleCharacteristic implements BleGattCharacteristic {
  _MethodChannelBleCharacteristic({
    required this._transport,
    required this._remoteId,
    required this._serviceUuid,
    required this._characteristicUuid,
    required this.properties,
  }) : _key = MethodChannelBleTransport._characteristicKey(
         _remoteId,
         _serviceUuid.str128,
         _characteristicUuid.str128,
       );

  final MethodChannelBleTransport _transport;
  final String _remoteId;
  final Guid _serviceUuid;
  final Guid _characteristicUuid;
  final String _key;

  @override
  final CharacteristicProperties properties;

  @override
  Guid get uuid => _characteristicUuid;

  final List<MultiStreamController<Uint8List>> _valueListeners =
      <MultiStreamController<Uint8List>>[];
  List<Uint8List> _pendingValues = <Uint8List>[];
  bool _captureEnabled = false;
  bool _notifyEnabled = false;
  bool _enabling = false;
  bool _disposed = false;

  void _ensureUsable(String op) {
    _transport._requireNotDisposed(op, _remoteId);
    if (_disposed) {
      throw PlatformException(
        code: op,
        message: 'characteristic is disposed',
        details: _remoteId,
      );
    }
  }

  @override
  Stream<Uint8List> get onValueReceived {
    return Stream<Uint8List>.multi((controller) {
      if (_disposed || _transport._disposed) {
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      _transport._activate();
      _valueListeners.add(controller);
      // The first listener transitions this notify epoch to live delivery.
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

  @override
  Future<void> setNotifyValue(bool enable) async {
    await _transport._ensureActivatedReady();
    _ensureUsable('setNotifyValue');
    if (enable) {
      _beginEnableEpoch();
    } else {
      _resetSession();
    }
    try {
      await _transport._invokeOp(
        op: 'setNotifyValue',
        method: 'setNotifyValue',
        remoteId: _remoteId,
        arguments: <String, Object?>{
          'remote_id': _remoteId,
          'service_uuid': _serviceUuid.str128,
          'characteristic_uuid': _characteristicUuid.str128,
          'enable': enable,
          'timeout_ms': MethodChannelBleTransport._operationTimeoutMs,
        },
      );
      if (enable) {
        _notifyEnabled = true;
        _enabling = false;
      } else {
        _resetSession();
      }
    } catch (_) {
      _resetSession();
      rethrow;
    }
  }

  @override
  Future<void> write(List<int> value, {bool withoutResponse = false}) async {
    await _transport._ensureActivatedReady();
    _ensureUsable('writeCharacteristic');
    await _transport._invokeOp(
      op: 'writeCharacteristic',
      method: 'writeCharacteristic',
      remoteId: _remoteId,
      arguments: <String, Object?>{
        'remote_id': _remoteId,
        'service_uuid': _serviceUuid.str128,
        'characteristic_uuid': _characteristicUuid.str128,
        'value': Uint8List.fromList(value),
        'without_response': withoutResponse,
        'timeout_ms': MethodChannelBleTransport._operationTimeoutMs,
      },
    );
  }

  void _beginEnableEpoch() {
    _pendingValues = <Uint8List>[];
    _captureEnabled = _valueListeners.isEmpty;
    _enabling = true;
  }

  void _resetSession() {
    _pendingValues = <Uint8List>[];
    _captureEnabled = false;
    _notifyEnabled = false;
    _enabling = false;
  }

  void _deliverValue(Uint8List value) {
    if (_disposed) return;
    if (!_notifyEnabled && !_enabling) return;
    if (_valueListeners.isNotEmpty) {
      for (final listener
          in List<MultiStreamController<Uint8List>>.of(_valueListeners)) {
        if (!listener.isClosed) listener.add(value);
      }
      return;
    }
    if (_captureEnabled) {
      _pendingValues.add(value);
    }
  }

  void _dispose() {
    _disposed = true;
    _resetSession();
    for (final listener
        in List<MultiStreamController<Uint8List>>.of(_valueListeners)) {
      if (!listener.isClosed) unawaited(listener.close());
    }
    _valueListeners.clear();
  }
}
