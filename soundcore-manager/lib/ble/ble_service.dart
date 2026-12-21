import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../protocol/frame.dart';
import '../protocol/models.dart';
import '../l10n/app_l10n.dart';
import '../platform/app_log.dart';
import 'advertisement.dart';
import 'ble_error_text.dart';
import 'ble_types.dart';
import 'emit_throttle.dart';
import 'transport/ble_transport.dart';
import 'transport/method_channel_ble_transport.dart';
import 'uuids.dart';

/// BLE scan / connect / notify pipeline for D3200.
///
/// Discovery matches Feishu: passive BLE advertisement scan (no classic pairing).
/// Connection is a direct GATT connect to WRITE/NOTIFY characteristics.
class BleService {
  BleService({BleTransport? transport})
    : _transport = transport ?? MethodChannelBleTransport();

  final BleTransport _transport;

  final _rxBuffer = <int>[];
  final _packetController = StreamController<DecodedPacket>.broadcast();
  final _scanController = StreamController<List<ScannedDevice>>.broadcast();
  final _connectionController = StreamController<bool>.broadcast();
  final _logController = StreamController<String>.broadcast();
  final _adapterOnController = StreamController<bool>.broadcast();

  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<List<int>>? _notifySub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<BluetoothAdapterState>? _adapterOnSub;

  BleRemoteDevice? _device;
  BleGattCharacteristic? _writeChar;

  /// True only after write/notify characteristics are ready.
  bool _fullyReady = false;

  /// True while [connect] is in progress (suppresses spurious disconnect UI).
  bool _connecting = false;

  /// Generation that owns [_connecting] and [_linkUpWaiter]. A superseded
  /// attempt's finally must not clear a newer attempt's connecting state.
  int? _connectingGen;

  /// Link-up waiter of the current attempt; [disconnect] completes it so a
  /// canceled attempt never waits for the 18 s timeout.
  Completer<void>? _linkUpWaiter;

  /// Monotonic generation of connect attempts. [connect] and [disconnect] both
  /// bump it; every await inside an attempt re-checks it so a teardown can
  /// never be followed by a late retry that reconnects the device.
  int _connectGen = 0;

  bool? _adapterWasOn;
  bool _adapterWatchInstalled = false;

  /// Replaces the private attempt body in host tests (no platform channel).
  @visibleForTesting
  Future<void> Function(BleRemoteDevice device, int attempt, int maxAttempts)?
  debugConnectOnce;

  /// Test seam replacing the platform disconnect in [_cleanupSession].
  ///
  /// The stand-in may complete never or throw: teardown must not wait for it
  /// and must absorb every failure.
  @visibleForTesting
  Future<dynamic> Function(dynamic device)? debugPlatformDisconnect;

  /// Test seams replacing the per-device calls used by [_connectOnce].
  @visibleForTesting
  Future<dynamic> Function(dynamic device)? debugDeviceConnect;

  @visibleForTesting
  bool Function(dynamic device)? debugDeviceIsConnected;

  @visibleForTesting
  Stream<BluetoothConnectionState> Function(dynamic device)?
  debugDeviceConnectionState;

  /// Settle wait before the first GATT attempt.
  @visibleForTesting
  Duration connectSettleDelay = const Duration(milliseconds: 300);

  /// Backoff between failed attempts; defaults to 600 ms × attempt.
  @visibleForTesting
  Duration Function(int attempt)? debugRetryDelay;

  /// Test seam replacing the permission/adapter preparation in [startScan].
  @visibleForTesting
  Future<void> Function()? debugPrepareScan;

  /// Test seam replacing the transport start-scan call in [startScan].
  @visibleForTesting
  Future<void> Function()? debugPlatformStartScan;

  /// Test seam replacing the transport stop-scan call in [_stopScanAndWait].
  @visibleForTesting
  Future<void> Function()? debugPlatformStopScan;

  /// Test seam replacing the platform scan-result stream.
  @visibleForTesting
  Stream<List<ScanResult>> Function()? debugScanResultSource;

  /// Leading + trailing merge window for [scanResults] batches.
  @visibleForTesting
  Duration scanResultsInterval = const Duration(milliseconds: 250);

  /// Extra settle wait after the platform reports the scan stopped.
  ///
  /// A zero duration skips the delayed wait (and its timer).
  @visibleForTesting
  Duration scanStopSettleDelay = const Duration(milliseconds: 200);

  /// Upper bound on waiting for the platform to report the scan stopped
  /// before a new round is armed.
  @visibleForTesting
  Duration scanStopWaitTimeout = const Duration(seconds: 3);

  late final EmitThrottle<List<ScannedDevice>> _scanThrottle = EmitThrottle(
    interval: scanResultsInterval,
    deliver: _emitScanBatch,
  );

  bool _disposed = false;

  /// Number of distinct peripherals (by remote id) seen in the current scan
  /// round, for diagnostics.
  ///
  /// Repeated advertisements of one peripheral count once; [startScan] resets
  /// the count at the start of every round.
  int adsSeen = 0;

  final Map<String, ScannedDevice> _found = {};
  final Set<String> _loggedIds = {};

  Stream<DecodedPacket> get packets => _packetController.stream;
  Stream<List<ScannedDevice>> get scanResults => _scanController.stream;
  Stream<bool> get connectionState => _connectionController.stream;
  Stream<String> get logs => _logController.stream;

  /// `true` edges only: a genuine non-`on` → `on` adapter transition.
  ///
  /// The first observed state only primes the edge detector, so an app start
  /// with Bluetooth already on does not look like a recovery. Fakes inherit an
  /// empty stream, so no test touches the platform channel.
  Stream<bool> get adapterOn => _adapterOnController.stream;

  bool get isConnected => _device != null && _writeChar != null && _fullyReady;
  bool get isConnecting => _connecting;
  BleRemoteDevice? get device => _device;

  int _rxLogCount = 0;

  /// Monotonic counter stamped on every decoded notification packet.
  ///
  /// This is the *receive* order, assigned before the packet is delivered to
  /// listeners, so code that issues a request can take a baseline and reject
  /// replies that had already arrived earlier even if their stream event is
  /// processed afterwards. Never reset while the service lives.
  int _rxSeq = 0;
  int get rxSeq => _rxSeq;

  void _log(String msg) {
    debugPrint('[BLE] $msg');
    if (!_logController.isClosed) _logController.add(msg);
  }

  void _emitConnection(bool up) {
    if (!_connectionController.isClosed) {
      _connectionController.add(up);
    }
  }

  void _ensureAdapterWatch() {
    if (_adapterWatchInstalled) return;
    _adapterWatchInstalled = true;
    _adapterOnSub = _transport.adapterState.listen(
      (state) {
        final on = state == BluetoothAdapterState.on;
        final previous = _adapterWasOn;
        _adapterWasOn = on;
        // The first observed state only primes the edge detector: an app start
        // with Bluetooth already on must not fire a spurious recovery.
        if (previous == null || previous == on) return;
        if (!_adapterOnController.isClosed) _adapterOnController.add(on);
      },
      onError: (Object error) {
        // The platform channel may be unavailable (host tests, unsupported
        // platforms); watching is best effort and must never surface as a
        // link error.
        _log('adapterState watch failed: $error');
      },
    );
  }

  Future<bool> ensurePermissions() async {
    if (Platform.isMacOS) {
      // macOS uses entitlements + system prompt on first CBCentral use.
      return true;
    }
    if (Platform.isAndroid) {
      final statuses = await [
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.locationWhenInUse,
      ].request();
      return statuses.values.every((s) => s.isGranted || s.isLimited);
    }
    if (Platform.isIOS) {
      final s = await Permission.bluetooth.request();
      return s.isGranted || s.isLimited || s.isRestricted;
    }
    return true;
  }

  /// Wait until CoreBluetooth / the adapter leaves the transient `unknown`
  /// state. macOS often reports `unknown` for a few hundred ms even when
  /// Control Center already shows Bluetooth On — treating that as "off"
  /// was a false negative.
  Future<BluetoothAdapterState> _waitForStableAdapterState({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    // Kick the transport so the platform creates its central manager.
    final stream = _transport.adapterState;
    final settled = Completer<BluetoothAdapterState>();
    StreamSubscription<BluetoothAdapterState>? subscription;
    subscription = stream
        .where(
          (s) =>
              s != BluetoothAdapterState.unknown &&
              s != BluetoothAdapterState.turningOn &&
              s != BluetoothAdapterState.turningOff,
        )
        .listen(
          (state) {
            if (!settled.isCompleted) settled.complete(state);
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!settled.isCompleted) {
              settled.completeError(error, stackTrace);
            }
          },
          onDone: () {
            // A transport whose platform layer is unavailable emits its
            // snapshot and closes the stream. Fall back to the last known
            // state instead of letting `.first` throw `StateError: No element`.
            if (!settled.isCompleted) {
              settled.complete(_transport.adapterStateNow);
            }
          },
        );

    try {
      return await settled.future.timeout(
        timeout,
        onTimeout: () {
          final now = _transport.adapterStateNow;
          _log(
            'Adapter state still unsettled after ${timeout.inSeconds}s → $now',
          );
          return now;
        },
      );
    } finally {
      await subscription.cancel();
    }
  }

  /// Ensures we can scan/connect. Throws a human-readable [Exception] on hard fail.
  Future<void> ensureBluetoothReady() async {
    _ensureAdapterWatch();
    if (!await _transport.isSupported()) {
      throw BleError(
        BleFailureKind.unsupported,
        AppL10n.current.bleErrorUnsupported,
      );
    }

    var state = await _waitForStableAdapterState();
    _log('Adapter state: $state');

    if (state == BluetoothAdapterState.on) return;

    if (state == BluetoothAdapterState.unauthorized) {
      final l = AppL10n.current;
      throw BleError(
        Platform.isMacOS
            ? BleFailureKind.permissionDeniedMacos
            : BleFailureKind.permissionDenied,
        Platform.isMacOS
            ? l.bleErrorPermissionDeniedMacos
            : l.bleErrorPermissionDenied,
      );
    }

    if (state == BluetoothAdapterState.unavailable) {
      throw BleError(
        BleFailureKind.unavailable,
        AppL10n.current.bleErrorUnavailable,
      );
    }

    if (state == BluetoothAdapterState.off) {
      throw BleError(
        BleFailureKind.adapterOff,
        AppL10n.current.bleErrorAdapterOff,
      );
    }

    // Still unknown after wait — on macOS try scanning anyway (CB may work).
    if (state == BluetoothAdapterState.unknown &&
        (Platform.isMacOS || Platform.isIOS)) {
      _log('Proceeding with uncertain adapter state on Apple platform');
      return;
    }

    throw BleError(
      BleFailureKind.notReady,
      AppL10n.current.bleErrorNotReady('$state'),
    );
  }

  /// Monotonic generation of scan requests. [startScan] and [stopScan] both
  /// bump it; every await inside [startScan] re-checks it so a stop (or a
  /// newer start) that lands mid-transition supersedes the in-flight round
  /// instead of letting it leave a late platform scan or subscription behind.
  int _scanGen = 0;

  /// Generation of the most recent [startScan] call, used to distinguish a
  /// superseded start from one overtaken by a newer start.
  int _scanStartGen = 0;

  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (_disposed) return;
    final gen = ++_scanGen;
    _scanStartGen = gen;

    StreamSubscription<List<ScanResult>>? installed;
    try {
      final prepare = debugPrepareScan;
      if (prepare != null) {
        await prepare();
      } else {
        await ensurePermissions();
        await ensureBluetoothReady();
      }
      if (_disposed || gen != _scanGen) return;

      // Cancel the previous round's subscription before clearing state: a late
      // batch from the old round must not leak into the new one.
      final old = _scanSub;
      _scanSub = null;
      await old?.cancel();
      if (_disposed || gen != _scanGen) return;

      _beginScanRound();
      await _stopScanAndWait();
      if (_disposed || gen != _scanGen) return;

      final source =
          debugScanResultSource?.call() ?? _transport.onScanResults;
      final sub = source.listen(_handleScanBatch);
      if (_disposed || gen != _scanGen) {
        await sub.cancel();
        return;
      }
      _scanSub = sub;
      installed = sub;

      // IMPORTANT: on macOS, `withServices: [D3200]` often returns **zero**
      // results without error (service UUID only in scan response / not filtered).
      // Always open-scan and filter in software — matches practical Feishu behavior
      // when the OS filter is unreliable.
      _log(
        'Open BLE scan (software filter for ${AnkerUuids.d3200Service.str128}, '
        'soundcore devices only)…',
      );

      final platformStart = debugPlatformStartScan;
      if (platformStart != null) {
        await platformStart();
      } else {
        await _transport.startScan(timeout: timeout);
      }
      if (_disposed) {
        // dispose ran while the platform start was in flight: release the
        // subscription and the platform scan so nothing outlives the service.
        if (identical(_scanSub, sub)) _scanSub = null;
        await sub.cancel();
        try {
          await (debugPlatformStopScan?.call() ?? _transport.stopScan());
        } catch (_) {}
        return;
      }
      if (gen != _scanGen) {
        // Superseded while the platform start was in flight: cancel only this
        // round's subscription. Skip the platform stop only while a newer
        // startScan still owns the current generation; if that newer call was
        // stopped or failed, nothing else will undo this late platform start.
        if (identical(_scanSub, sub)) _scanSub = null;
        await sub.cancel();
        final newerStartStillOwns =
            _scanGen == _scanStartGen && gen != _scanStartGen;
        if (!newerStartStillOwns) {
          try {
            await (debugPlatformStopScan?.call() ?? _transport.stopScan());
          } catch (_) {}
        }
      }
    } catch (_) {
      if (gen == _scanGen) {
        // This start failed while it still owned the scan request: relinquish
        // ownership so no in-flight round skips its platform stop, and undo
        // anything this round installed.
        if (gen == _scanStartGen) _scanStartGen = 0;
        if (identical(_scanSub, installed)) _scanSub = null;
        await installed?.cancel();
        try {
          await (debugPlatformStopScan?.call() ?? _transport.stopScan());
        } catch (_) {}
      }
      rethrow;
    }
  }

  void _beginScanRound() {
    if (_disposed) return;
    _found.clear();
    _loggedIds.clear();
    adsSeen = 0;
    _scanThrottle.reset();
    if (!_scanController.isClosed) {
      _scanController.add(<ScannedDevice>[]);
    }
  }

  void _emitScanBatch(List<ScannedDevice> list) {
    if (!_disposed && !_scanController.isClosed) {
      _scanController.add(list);
    }
  }

  void _handleScanBatch(List<ScanResult> results) {
    if (_disposed || results.isEmpty) return;
    for (final r in results) {
      final id = r.remoteId;

      // Count and log each unique peripheral once per scan round.
      if (_loggedIds.add(id)) {
        adsSeen++;
        _log('ADV ${AdvertisementParser.debugSummary(r)}');
      }

      final parsed = AdvertisementParser.tryParse(r);
      if (parsed != null) {
        // CoreBluetooth may surface the same physical peripheral under more
        // than one transient identifier. The D3200 advertisement includes
        // its stable MAC, so use that as the scan-list identity when present.
        final mac = parsed.macAddress
            ?.replaceAll(':', '')
            .trim()
            .toUpperCase();
        final scanKey = mac != null && mac.isNotEmpty
            ? 'mac:$mac'
            : 'id:${parsed.id}';
        // One MATCH line per peripheral per scan round: the same ad repeats
        // many times per second and every line is forwarded to the log
        // listener, so logging per advertisement is itself a UI notify storm.
        // `_found.clear()` in `_beginScanRound()` is the per-round boundary.
        final firstMatch = !_found.containsKey(scanKey);
        _found[scanKey] = parsed;
        if (firstMatch) {
          _log(
            'MATCH ${parsed.displayName} mac=${parsed.macAddress} '
            'uuid=${parsed.serviceUuid} rssi=${parsed.rssi}',
          );
        }
      }
    }
    final list = _found.values.toList()
      ..sort((a, b) {
        final sa = a.isD3200 ? 0 : (a.looksLikeSoundcore ? 1 : 2);
        final sb = b.isD3200 ? 0 : (b.looksLikeSoundcore ? 1 : 2);
        if (sa != sb) return sa - sb;
        return b.rssi.compareTo(a.rssi);
      });
    _scanThrottle.submit(list);
  }

  Future<void> stopScan() async {
    _scanGen++;
    await _stopScanAndWait();
  }

  /// Whether iOS/macOS already has the persisted recorder connected.
  ///
  /// With CoreBluetooth state restoration enabled, a peripheral can be
  /// restored before Dart creates this service. The recorder then stops
  /// advertising, so a scan cannot rediscover it; the saved remote id must be
  /// adopted directly instead.
  Future<bool> isD3200ConnectedToSystem(String remoteId) async {
    if (!Platform.isIOS && !Platform.isMacOS) return false;

    try {
      await ensureBluetoothReady();
      final normalizedId = remoteId.toLowerCase();
      final appConnected = _transport.connectedRemoteIds.any(
        (id) => id.toLowerCase() == normalizedId,
      );
      if (appConnected) {
        _log('Restored app connection for $remoteId');
        return true;
      }

      final systemDevices = await _transport.systemDevices([
        AnkerUuids.d3200Service,
      ]);
      final systemConnected = systemDevices.any(
        (id) => id.toLowerCase() == normalizedId,
      );
      if (systemConnected) {
        _log('Found system-connected D3200 $remoteId');
      }
      return systemConnected;
    } catch (error) {
      _log('System-connected D3200 lookup failed: $error');
      return false;
    }
  }

  /// Stop scan and wait until the central reports not scanning.
  /// Concurrent scan + connect is a common cause of flaky first GATT connect.
  Future<void> _stopScanAndWait() async {
    final wasScanning = _transport.isScanningNow || _scanSub != null;
    final sub = _scanSub;
    _scanSub = null;
    await sub?.cancel();
    try {
      await (debugPlatformStopScan?.call() ?? _transport.stopScan());
    } catch (_) {}
    _scanThrottle.flushNow();

    if (!wasScanning) return;

    // Wait for platform scan to fully stop (macOS/iOS especially).
    final deadline = DateTime.now().add(scanStopWaitTimeout);
    while (_transport.isScanningNow && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // Extra settle so CoreBluetooth releases the radio for connect.
    final settle = scanStopSettleDelay;
    if (settle > Duration.zero) {
      await Future<void>.delayed(settle);
    }
  }

  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    _ensureAdapterWatch();
    final entryGen = _connectGen;
    if (_connecting) {
      _log('Connect already in progress — ignoring concurrent request');
      // Wait for the in-flight connect to finish rather than racing.
      final deadline = DateTime.now().add(const Duration(seconds: 45));
      while (_connecting && DateTime.now().isBefore(deadline)) {
        // A disconnect (or a newer explicit connect) cancels this queued
        // request: never let a waiter reconnect a device the user just tore
        // down.
        if (_connectGen != entryGen) {
          throw BleError(
            BleFailureKind.connectCancelled,
            AppL10n.current.bleErrorConnectCancelled,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (_connectGen != entryGen) {
        throw BleError(
          BleFailureKind.connectCancelled,
          AppL10n.current.bleErrorConnectCancelled,
        );
      }
      if (isConnected && _device?.remoteId == remoteId) return;
      if (_connecting) {
        throw BleError(
          BleFailureKind.connectInProgress,
          AppL10n.current.bleErrorConnectInProgress,
        );
      }
      // If previous failed, fall through to a fresh attempt.
    }

    final gen = ++_connectGen;
    _connecting = true;
    _connectingGen = gen;
    try {
      // Stop scanning first — concurrent scan often breaks GATT on macOS/iOS.
      _scanGen++;
      await _stopScanAndWait();
      if (gen != _connectGen) return;

      // Tear down any previous session without broadcasting false disconnect
      // storms if we were never fully ready. Local state clears synchronously;
      // platform teardown is fire-and-forget so a stuck platform connect/write
      // cannot block this attempt.
      final wasReady = _fullyReady;
      _cleanupSession(emitDisconnect: wasReady);
      if (gen != _connectGen) return;
      await Future<void>.delayed(connectSettleDelay);
      if (gen != _connectGen) return;

      final device = _transport.peer(remoteId);
      _device = device;

      Object? lastError;
      const maxAttempts = 4;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        if (gen != _connectGen) return;
        try {
          await _connectOnce(
            device,
            attempt: attempt,
            maxAttempts: maxAttempts,
            gen: gen,
          );
          if (gen != _connectGen) return;
          if (debugConnectOnce != null) {
            // The injected attempt replaces the platform body and establishes
            // no real link; there is nothing to publish.
            return;
          }
          // Publish `true` only for a link that is still this generation's,
          // still up, and still has the write characteristic.
          final connectedNow = debugDeviceIsConnected != null
              ? debugDeviceIsConnected!(device)
              : device.isConnected;
          if (!identical(_device, device) ||
              !connectedNow ||
              _writeChar == null) {
            throw StateError('Device dropped right after connect');
          }
          _fullyReady = true;
          _emitConnection(true);
          return;
        } on _ConnectSuperseded {
          // The superseding generation owns teardown; touch no shared field
          // and never disconnect the device it may now be using.
          _log('Connect attempt superseded by a newer generation');
          return;
        } catch (e) {
          if (gen != _connectGen) return; // superseded meanwhile
          lastError = e;
          // `_log` only reaches debugPrint here, which is a no-op in release:
          // keep the PlatformException code/domain in the shared log file.
          logAppError('BLE connect attempt $attempt/$maxAttempts', e);
          _log('Connect attempt $attempt/$maxAttempts failed: $e');
          _writeChar = null;
          _fullyReady = false;
          // Best effort and non-blocking: the platform operation may still be
          // held by the attempt that just failed (e.g. a stuck platform
          // connect).
          _startPlatformDisconnect(device);
          if (gen != _connectGen) return;
          await _connSub?.cancel();
          _connSub = null;
          await _notifySub?.cancel();
          _notifySub = null;
          if (gen != _connectGen) return;
          if (attempt < maxAttempts) {
            // Longer backoff: radio / peripheral often needs 1–2s after a fail.
            final delay = debugRetryDelay?.call(attempt) ??
                Duration(milliseconds: 600 * attempt);
            _log('Retrying in ${delay.inMilliseconds}ms…');
            await Future<void>.delayed(delay);
            if (gen != _connectGen) return;
          }
        }
      }

      if (gen != _connectGen) return;
      _device = null;
      _writeChar = null;
      _fullyReady = false;
      _emitConnection(false);
      throw BleError(
        BleFailureKind.mapped,
        _friendlyConnectError(lastError),
        includesAction: true,
      );
    } finally {
      if (_connectingGen == gen) {
        _connecting = false;
        _connectingGen = null;
      }
    }
  }

  void _cancelLinkUpWait() {
    final waiter = _linkUpWaiter;
    _linkUpWaiter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }

  /// Starts a best-effort platform disconnect without waiting for it.
  ///
  /// Local state is already cleared; the disconnect is fire-and-forget so a
  /// stuck platform connect/write cannot block teardown. Failures, synchronous
  /// throws and never-completing futures are absorbed; no timer is created on
  /// this path.
  void _startPlatformDisconnect(BleRemoteDevice device) {
    final debug = debugPlatformDisconnect;
    try {
      final Future<dynamic> pending = debug != null
          ? debug(device)
          : device.disconnect();
      unawaited(pending.then<void>((_) {}, onError: (Object _) {}));
    } catch (_) {
      // Local state is already cleared; the platform failure is inert.
    }
  }

  Future<void> _connectOnce(
    BleRemoteDevice device, {
    required int attempt,
    required int maxAttempts,
    required int gen,
  }) async {
    final injected = debugConnectOnce;
    if (injected != null) {
      await injected(device, attempt, maxAttempts);
      return;
    }
    if (gen != _connectGen) throw const _ConnectSuperseded();

    bool isConnectedNow() {
      final probe = debugDeviceIsConnected;
      return probe != null ? probe(device) : device.isConnected;
    }

    _log(
      'GATT connect to ${device.remoteId} '
      '(attempt $attempt/$maxAttempts, no classic pairing)…',
    );

    // Wire connection listener BEFORE connect so we never miss the event.
    await _connSub?.cancel();
    if (gen != _connectGen) throw const _ConnectSuperseded();
    final linkUp = Completer<void>();
    Object? linkUpError;
    var sawInitialState = false;
    // Registered so disconnect() can cancel the wait immediately.
    _linkUpWaiter = linkUp;
    try {
      final stateSource =
          debugDeviceConnectionState?.call(device) ?? device.connectionState;
      _connSub = stateSource.listen((s) {
        // A stale peripheral's events must never clear the new link's
        // characteristics or publish `false` on its behalf.
        if (gen != _connectGen) return;
        final up = s == BluetoothConnectionState.connected;
        _log('connectionState → $s');
        if (!sawInitialState) {
          sawInitialState = true;
          // The transport contract replays the current state first. A
          // disconnected replay describes the state before this request; only
          // a connected replay already proves the link is up.
          if (!up) return;
        }
        if (up && !linkUp.isCompleted) {
          linkUp.complete();
        }
        // Only broadcast *true* after GATT is fully ready (_fullyReady).
        // Emitting false while connected-but-not-ready was resetting UI phase
        // mid-connect and allowing multi-tap races.
        if (!up) {
          _writeChar = null;
          if (!linkUp.isCompleted) {
            // Accepted-only connect: didFailToConnect arrives as a
            // disconnected event without ever publishing connected. Fail the
            // link-up wait now instead of holding the attempt for 18 s.
            linkUpError ??= PlatformException(
              code: 'connect',
              message: 'device is disconnected',
              details: device.remoteId,
            );
            linkUp.complete();
          }
          if (_fullyReady) {
            _fullyReady = false;
            _emitConnection(false);
          }
        }
      });

      // Already linked from a previous partial attempt?
      if (isConnectedNow()) {
        _log('Device already reports connected — discovering services');
        if (!linkUp.isCompleted) linkUp.complete();
      } else {
        try {
          // Direct BLE connect — equivalent to Feishu "dock" one-tap connect.
          final connectDebug = debugDeviceConnect;
          if (connectDebug != null) {
            await connectDebug(device);
          } else {
            await device.connect(timeout: const Duration(seconds: 25));
          }
        } catch (e) {
          // The port may throw if already connecting/connected — recover if
          // the link is up.
          final msg = e.toString().toLowerCase();
          if (isConnectedNow() ||
              msg.contains('already_connected') ||
              msg.contains('already connected')) {
            _log('connect() reported already connected: $e');
            if (!linkUp.isCompleted) linkUp.complete();
          } else {
            rethrow;
          }
        }
      }
      if (gen != _connectGen) throw const _ConnectSuperseded();

      // Wait until CoreBluetooth reports connected (connect() can return early).
      if (isConnectedNow()) {
        if (!linkUp.isCompleted) linkUp.complete();
      } else {
        await linkUp.future.timeout(
          const Duration(seconds: 18),
          onTimeout: () {
            throw TimeoutException('Timed out waiting for GATT connected state');
          },
        );
      }
      if (gen != _connectGen) throw const _ConnectSuperseded();
      final connectFailure = linkUpError;
      if (connectFailure != null) {
        throw connectFailure;
      }
    } finally {
      if (identical(_linkUpWaiter, linkUp)) {
        _linkUpWaiter = null;
      }
    }
    if (gen != _connectGen) throw const _ConnectSuperseded();

    // Give the link a moment to stabilize before service discovery.
    // Fixes PlatformException(discoverServices, device is disconnected, …).
    await Future<void>.delayed(
      Duration(milliseconds: Platform.isMacOS || Platform.isIOS ? 500 : 350),
    );
    if (gen != _connectGen) throw const _ConnectSuperseded();
    if (!isConnectedNow()) {
      throw StateError('Device dropped right after connect');
    }

    if (gen != _connectGen) throw const _ConnectSuperseded();

    final services = await _discoverServicesWithRetry(device, gen: gen);
    if (gen != _connectGen) throw const _ConnectSuperseded();

    for (final s in services) {
      _log('  service ${s.uuid}');
    }

    final selected = _selectCharacteristics(services);
    final write = selected.write;
    final notify = selected.notify;

    if (write == null) {
      throw StateError('Write characteristic not found (expected …7777…)');
    }
    if (notify == null) {
      throw StateError('Notify characteristic not found (expected …8888…)');
    }

    if (gen != _connectGen) throw const _ConnectSuperseded();
    _writeChar = write;
    _rxBuffer.clear();

    // Enable notify with a short retry — occasional macOS flake.
    Object? notifyErr;
    for (var i = 0; i < 3; i++) {
      try {
        await notify.setNotifyValue(true);
        notifyErr = null;
        break;
      } catch (e) {
        notifyErr = e;
        _log('setNotifyValue failed ($e), retry ${i + 1}/3');
        await Future<void>.delayed(Duration(milliseconds: 200 * (i + 1)));
        if (gen != _connectGen) throw const _ConnectSuperseded();
        if (!isConnectedNow()) {
          throw StateError('Device disconnected while enabling notify');
        }
      }
    }
    if (notifyErr != null) throw notifyErr;

    await _notifySub?.cancel();
    if (gen != _connectGen) throw const _ConnectSuperseded();
    _notifySub = notify.onValueReceived.listen((data) {
      // Drop notifications that arrive from a stale link before the cancel
      // lands: they belong to a session that no longer exists.
      if (gen != _connectGen) return;
      _onBytes(data);
    });
    device.cancelWhenDisconnected(_notifySub!);

    _log(
      'Connected. write=${write.uuid} notify=${notify.uuid} '
      'services=${services.length} mtu=${device.mtuNow}',
    );
  }

  /// Pure characteristic selection over discovered services.
  static ({BleGattCharacteristic? write, BleGattCharacteristic? notify})
  _selectCharacteristics(List<BleGattService> services) {
    BleGattCharacteristic? write;
    BleGattCharacteristic? notify;

    // 1) Exact protocol UUIDs (0x7777/0x8888): D3200-owned services first,
    //    then every service — the UUIDs are protocol constants and may live
    //    outside the advertised 020cf5da service on some firmwares.
    final ordered = <BleGattService>[
      ...services.where((s) => AnkerUuids.isD3200Service(s.uuid)),
      ...services.where((s) => !AnkerUuids.isD3200Service(s.uuid)),
    ];
    for (final svc in ordered) {
      for (final c in svc.characteristics) {
        if (write == null &&
            AnkerUuids.isWrite(c.uuid) &&
            (c.properties.write || c.properties.writeWithoutResponse)) {
          write = c;
        }
        if (notify == null &&
            AnkerUuids.isRead(c.uuid) &&
            (c.properties.notify ||
                c.properties.indicate ||
                c.properties.read)) {
          notify = c;
        }
      }
    }

    // 2) Fallback: any writable/notifiable characteristic, but only inside a
    //    D3200 service. Never bind the transport to an unrelated GATT service.
    if (write == null || notify == null) {
      for (final svc in services.where(
        (s) => AnkerUuids.isD3200Service(s.uuid),
      )) {
        for (final c in svc.characteristics) {
          write ??= (c.properties.write || c.properties.writeWithoutResponse)
              ? c
              : null;
          notify ??= (c.properties.notify || c.properties.indicate) ? c : null;
        }
      }
    }
    return (write: write, notify: notify);
  }

  /// Test-only entry point for [_selectCharacteristics].
  @visibleForTesting
  static ({BleGattCharacteristic? write, BleGattCharacteristic? notify})
  debugSelectCharacteristics(List<BleGattService> services) =>
      _selectCharacteristics(services);

  Future<List<BleGattService>> _discoverServicesWithRetry(
    BleRemoteDevice device, {
    required int gen,
  }) async {
    Object? lastError;
    for (var i = 0; i < 4; i++) {
      if (gen != _connectGen) throw const _ConnectSuperseded();
      final connectedNow = debugDeviceIsConnected != null
          ? debugDeviceIsConnected!(device)
          : device.isConnected;
      if (!connectedNow) {
        throw StateError('Device disconnected during service discovery');
      }
      try {
        _log('Discovering services (try ${i + 1}/4)…');
        final services = await device.discoverServices();
        if (gen != _connectGen) throw const _ConnectSuperseded();
        if (services.isNotEmpty) return services;
        lastError = StateError('discoverServices returned empty list');
        _log('Empty services list — retrying…');
      } catch (e) {
        if (e is _ConnectSuperseded) rethrow;
        lastError = e;
        _log('discoverServices failed ($e)');
      }
      // Increasing settle: 400 → 700 → 1000 ms
      await Future<void>.delayed(Duration(milliseconds: 400 + i * 300));
      if (gen != _connectGen) throw const _ConnectSuperseded();
    }
    throw lastError ?? StateError('Service discovery failed');
  }

  static String _friendlyConnectError(Object? e) {
    final s = e?.toString() ?? 'unknown error';
    final l = AppL10n.current;
    if (s.contains('discoverServices') && s.contains('disconnected')) {
      return l.bleErrorGattDisconnected;
    }
    if (s.contains('Timeout') || s.contains('timeout')) {
      return l.bleErrorConnectTimeout;
    }
    // Anything else is unmapped: one safe reason + action, never the raw
    // PlatformException/StateError text.
    return bleErrorText(e);
  }

  void _onBytes(List<int> data) {
    if (data.isEmpty) return;
    _rxBuffer.addAll(data);
    final packets = ProtocolFrame.processBuffer(_rxBuffer);
    for (final p in packets) {
      // A hex dump per packet (50/s) floods the UI log stream and steals time
      // from BLE event handling; keep only a periodic summary line.
      _rxLogCount++;
      if (_rxLogCount % 50 == 1) {
        _log('RX $p');
      }
      _packetController.add(p.withRxSeq(++_rxSeq));
    }
  }

  Future<void> writeCommand(List<int> frame) async {
    final c = _writeChar;
    if (c == null || !_fullyReady) {
      throw BleError(
        BleFailureKind.notConnected,
        AppL10n.current.menuStateDisconnected,
      );
    }
    _log('TX ${frame.toHex()}');
    final withoutResp = c.properties.writeWithoutResponse;
    await c.write(frame, withoutResponse: withoutResp);
  }

  void _cleanupSession({required bool emitDisconnect}) {
    // Clear every local field synchronously before any platform work: a
    // blocked or slow disconnect must not leave isConnected/device pointing at
    // the torn-down session or delay the disconnect notification.
    final oldDevice = _device;
    final oldNotify = _notifySub;
    final oldConn = _connSub;
    _notifySub = null;
    _connSub = null;
    _device = null;
    _writeChar = null;
    _rxBuffer.clear();
    final wasReady = _fullyReady;
    _fullyReady = false;
    if (oldNotify != null) {
      unawaited(oldNotify.cancel().then<void>((_) {}, onError: (Object _) {}));
    }
    if (oldConn != null) {
      unawaited(oldConn.cancel().then<void>((_) {}, onError: (Object _) {}));
    }
    if (oldDevice != null) _startPlatformDisconnect(oldDevice);
    if (emitDisconnect && wasReady) {
      _emitConnection(false);
    }
  }

  Future<void> disconnect() {
    _connectGen++; // invalidate any in-flight attempt / retry loop
    _cancelLinkUpWait();
    _connecting = false;
    _connectingGen = null;
    _cleanupSession(emitDisconnect: false);
    // Always notify UI we are down (even if never fully ready), exactly once.
    _emitConnection(false);
    return Future<void>.value();
  }

  Future<void> dispose() async {
    _disposed = true;
    _scanThrottle.dispose();
    await disconnect();
    await stopScan();
    await _transport.dispose();
    await _adapterOnSub?.cancel();
    _adapterOnSub = null;
    await _packetController.close();
    await _scanController.close();
    await _connectionController.close();
    await _logController.close();
    await _adapterOnController.close();
  }
}

/// Raised inside an attempt that a newer connect generation superseded.
class _ConnectSuperseded implements Exception {
  const _ConnectSuperseded();
}
