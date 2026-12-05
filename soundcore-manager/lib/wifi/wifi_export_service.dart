import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../crypto/device_crypto.dart';
import '../platform/app_paths.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import 'wifi_export_error.dart';

/// SoftAP credentials + endpoint returned by the device after 1A05.
class WifiEndpoint {
  WifiEndpoint({
    required this.ssid,
    required this.password,
    required this.ip,
    required this.port,
  });

  final String ssid;
  final String password;
  final String ip;
  final int port;

  String get displayEndpoint => '$ip:$port';

  @override
  String toString() => 'WifiEndpoint($ssid → $displayEndpoint)';
}

enum ExportPhase {
  idle,
  openingSoftAp,
  awaitJoin,
  connectingWs,
  transferring,
  closing,
  done,
  error,
}

class ExportProgress {
  ExportProgress({
    this.phase = ExportPhase.idle,
    this.message = '',
    this.ssid,
    this.password,
    this.endpoint,
    this.currentFileId,
    this.currentFileIndex = 0,
    this.totalFiles = 0,
    this.bytesReceived = 0,
    this.bytesExpected = 0,
    this.savedPaths = const [],
    this.error,
  });

  final ExportPhase phase;
  final String message;
  final String? ssid;
  final String? password;
  final WifiEndpoint? endpoint;
  final int? currentFileId;
  final int currentFileIndex;
  final int totalFiles;
  final int bytesReceived;
  final int bytesExpected;
  final List<String> savedPaths;
  final String? error;

  double get fileFraction {
    if (bytesExpected <= 0) return 0;
    return (bytesReceived / bytesExpected).clamp(0.0, 1.0);
  }

  double get batchFraction {
    if (totalFiles <= 0) return 0;
    final done = currentFileIndex.clamp(0, totalFiles);
    final partial = fileFraction / totalFiles;
    return ((done / totalFiles) + partial).clamp(0.0, 1.0);
  }

  ExportProgress copyWith({
    ExportPhase? phase,
    String? message,
    String? ssid,
    String? password,
    WifiEndpoint? endpoint,
    int? currentFileId,
    int? currentFileIndex,
    int? totalFiles,
    int? bytesReceived,
    int? bytesExpected,
    List<String>? savedPaths,
    String? error,
    bool clearError = false,
  }) {
    return ExportProgress(
      phase: phase ?? this.phase,
      message: message ?? this.message,
      ssid: ssid ?? this.ssid,
      password: password ?? this.password,
      endpoint: endpoint ?? this.endpoint,
      currentFileId: currentFileId ?? this.currentFileId,
      currentFileIndex: currentFileIndex ?? this.currentFileIndex,
      totalFiles: totalFiles ?? this.totalFiles,
      bytesReceived: bytesReceived ?? this.bytesReceived,
      bytesExpected: bytesExpected ?? this.bytesExpected,
      savedPaths: savedPaths ?? this.savedPaths,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// Wi‑Fi SoftAP + WebSocket fast transfer (reverse-engineered protocol;
/// no public protocol specification is shipped with this repo).
///
/// Flow:
/// 1. BLE `1A05` with phone-chosen SSID/password (`WiFi-{ts}` / `{ts}`)
/// 2. Device replies `1A05` with IP:port over BLE
/// 3. User joins SoftAP (manual on macOS/iOS; Android may auto-join later)
/// 4. WebSocket `ws|wss://ip:port` + UDP keepalive `:32003`
/// 5. For each file: hex text `1A07` request → `1A07` head → `1A08` slices → `1A0A`
/// 6. Text `FINISH` + BLE `1A02` close
class WifiExportService {
  WifiExportService({
    required this.blePackets,
    required this.bleWrite,
    DeviceCrypto? crypto,
    this.fileDoneGrace = const Duration(seconds: 3),
  }) : crypto = crypto ?? DeviceCrypto();

  final Stream<DecodedPacket> blePackets;
  final Future<void> Function(List<int> frame) bleWrite;
  final DeviceCrypto crypto;

  /// How long to wait for the device's 1A/0A after a file's byte count is
  /// complete. The device can send it late; if the next file's request goes
  /// out first, that stale done would complete the next file's completer
  /// before any of its data arrives. Tests shorten this.
  final Duration fileDoneGrace;

  /// Soundcore SDK default `wifiConnectionDelayMS` for D3200 SoftAP startup.
  static const softApStartupDelay = Duration(seconds: 10);
  static const webSocketReadyTimeout = Duration(seconds: 6);
  static const webSocketRetryDelay = Duration(milliseconds: 500);

  /// Detect the device subnet without opening its single embedded WSS listener.
  /// The Soundcore SDK checks the joined Wi-Fi network before connecting; a raw
  /// TCP probe can occupy port 443 while the device waits for a TLS handshake.
  static Future<bool> isOnSoftApNetwork(WifiEndpoint ep) async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      return sharesIpv4Subnet(
        ep.ip,
        interfaces.expand(
          (interface) => interface.addresses.map((a) => a.address),
        ),
      );
    } catch (_) {
      return false;
    }
  }

  @visibleForTesting
  static bool sharesIpv4Subnet(String deviceIp, Iterable<String> localIps) {
    final device = InternetAddress.tryParse(deviceIp);
    if (device == null || device.type != InternetAddressType.IPv4) return false;
    final target = device.rawAddress;
    return localIps.any((address) {
      final local = InternetAddress.tryParse(address);
      if (local == null || local.type != InternetAddressType.IPv4) return false;
      final bytes = local.rawAddress;
      return bytes[0] == target[0] &&
          bytes[1] == target[1] &&
          bytes[2] == target[2] &&
          bytes[3] != target[3];
    });
  }

  /// Match the exact RFC 6455 handshake emitted by the SDK's OkHttp client
  /// (`okhttp/3.12.13.18` — see decompiled `vv7.d.a()` /
  /// `WiFiWebSocketManager`), byte-for-byte. Two things about `dart:io`'s
  /// [HttpClient] diverge from that on the wire:
  ///  - `HttpHeaders.xxxHeader` constants (and any name set without
  ///    `preserveHeaderCase`) are serialized lowercase (`upgrade:`,
  ///    `sec-websocket-key:`, …). A minimal embedded HTTP/WS parser on the
  ///    recorder doing case-sensitive matching (e.g. `strstr("Upgrade:")`)
  ///    would never recognize the request as an upgrade and reply 400 —
  ///    every header below must be set with its real HTTP casing.
  ///  - Dart's client adds `Cache-Control` and omits `Accept-Encoding`/
  ///    `User-Agent`; OkHttp's `BridgeInterceptor` does the opposite.
  @visibleForTesting
  static Future<WebSocket> connectSdkWebSocket(
    String url,
    HttpClient client,
  ) async {
    final wsUri = Uri.parse(url);
    final httpUri = wsUri.replace(
      scheme: wsUri.scheme == 'wss' ? 'https' : 'http',
    );
    final nonce = Uint8List(16);
    final random = Random.secure();
    for (var i = 0; i < nonce.length; i++) {
      nonce[i] = random.nextInt(256);
    }
    final key = base64Encode(nonce);

    client.autoUncompress = false;
    final request = await client.openUrl('GET', httpUri);
    request.followRedirects = false;
    request.headers
      ..removeAll(HttpHeaders.cacheControlHeader)
      ..set(
        'Host',
        httpUri.hasPort ? '${httpUri.host}:${httpUri.port}' : httpUri.host,
        preserveHeaderCase: true,
      )
      ..set('Upgrade', 'websocket', preserveHeaderCase: true)
      ..set('Connection', 'Upgrade', preserveHeaderCase: true)
      ..set('Sec-WebSocket-Key', key, preserveHeaderCase: true)
      ..set('Sec-WebSocket-Version', '13', preserveHeaderCase: true)
      ..set('Accept-Encoding', 'gzip', preserveHeaderCase: true)
      ..set('User-Agent', 'okhttp/3.12.13.18', preserveHeaderCase: true);

    final response = await request.close();
    if (response.statusCode != HttpStatus.switchingProtocols ||
        response.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() !=
            'websocket' ||
        !(response.headers[HttpHeaders.connectionHeader] ?? const []).any(
          (value) => value.toLowerCase() == 'upgrade',
        )) {
      final status = response.statusCode;
      await response.drain<void>();
      throw WebSocketException(
        'SDK-compatible WebSocket upgrade failed (HTTP $status)',
        status,
      );
    }

    const guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
    final digest = SHA1Digest().process(
      Uint8List.fromList(utf8.encode('$key$guid')),
    );
    final expectedAccept = base64Encode(digest);
    if (response.headers.value('Sec-WebSocket-Accept') != expectedAccept) {
      await response.drain<void>();
      throw const WebSocketException('Invalid Sec-WebSocket-Accept response');
    }

    final socket = await response.detachSocket();
    return WebSocket.fromUpgradedSocket(
      socket,
      serverSide: false,
      compression: CompressionOptions.compressionOff,
    );
  }

  final _progressController = StreamController<ExportProgress>.broadcast();
  Stream<ExportProgress> get progress => _progressController.stream;

  ExportProgress _progress = ExportProgress();
  ExportProgress get current => _progress;

  Completer<WifiEndpoint>? _wifiConfigCompleter;
  StreamSubscription<DecodedPacket>? _bleSub;
  WebSocketChannel? _ws;
  HttpClient? _wsClient;
  StreamSubscription? _wsSub;
  RawDatagramSocket? _udp;
  Timer? _udpTimer;
  final _rxBuffer = <int>[];
  Completer<void>? _fileDone;
  Completer<FileHeadInfo>? _fileHead;
  IOSink? _fileSink;
  int _sliceBytes = 0;
  int _expectedSize = 0;
  bool _cancelled = false;

  /// Monotonic cancel generation, never reset by [openSoftAp].
  ///
  /// [_cancelled] alone is session-wide: [openSoftAp] clears it for the next
  /// export while a cancelled `transferFiles` may still be unwinding, and that
  /// old coroutine must not publish its `.part`. Every publish decision
  /// compares against the epoch captured when the transfer started.
  int _cancelEpoch = 0;
  Completer<void> _cancelSignal = Completer<void>();
  String? _activeFileId;
  int? _requestedFileId;
  int? _mismatchedHeadId;
  bool _decryptEnabled = false;
  int _decryptedChunks = 0;
  int _rawFallbackChunks = 0;

  /// Identity of the attempt that currently owns the instance fields.
  ///
  /// `_requestedFileId`/`_activeFileId` are values, so two overlapping attempts
  /// for the *same* fileId are indistinguishable by them. Cleanup (`.part`
  /// deletion, decryptor clear, `_acceptingSlices` reset) must only touch the
  /// resources of its own attempt; a cancelled predecessor unwinding after a
  /// newer session started must not delete the new `.part` or clear its key.
  int _attemptSeq = 0;
  int? _activeAttemptToken;

  /// A 1A/07 head for this file has been seen. Slices before it cannot be
  /// classified as plaintext or ciphertext, so they are never written.
  bool _headReceived = false;

  /// Set while [_transferOne] accepts slices; cleared before validation so a
  /// late tail cannot mutate the byte count that was just verified.
  bool _acceptingSlices = false;

  /// A 1A/0A carries no file id. While the current file has not accepted a
  /// single slice, a done frame can only be a late completion of the previous
  /// file; completing [_fileDone] here would abort the new file before its
  /// first byte. Cleared by the first accepted slice.
  bool _ignoreDoneBeforeData = false;

  /// How many recent frames keep their content hash for retransmit detection.
  ///
  /// The stream is sequence-ordered: a frame more than this many positions
  /// behind [_lastSeq] can only be a very late link duplicate. Forgetting its
  /// hash makes that frame fail the contiguity check instead of being silently
  /// dropped, which fails closed rather than accepting unverifiable bytes.
  /// 4096 frames ≈ 82 s at the device's 20 ms cadence and caps the table well
  /// below 1 MB even for a multi-hour file. The completion check no longer
  /// needs every historical hash: [_lastSeq] proves contiguous 0…N coverage.
  static const _dedupWindowFrames = 4096;

  /// Per-file `seq → hash` of recently accepted (post-decrypt) frames. A
  /// duplicate with identical bytes is a link retransmit and is dropped; the
  /// same seq with different bytes is corruption and fails the transfer.
  final _seenSeqHashes = <int, int>{};

  /// Test-only view of the bounded retransmit table.
  @visibleForTesting
  int get retainedFrameHashes => _seenSeqHashes.length;

  /// Test-only count of attempts that entered the device-done grace wait.
  ///
  /// A cancel test needs to land inside that exact window (bytes verified,
  /// 1A/0A not yet arrived) without a fixed sleep. Polling this counter is the
  /// deterministic signal that G1 passed and the publish path is waiting.
  @visibleForTesting
  int get deviceDoneGraceWaits => _deviceDoneGraceWaits;

  int _deviceDoneGraceWaits = 0;

  /// Highest accepted seq. WiFi transport is TCP-ordered, so a jump means the
  /// stream already lost a frame and can never be complete.
  int _lastSeq = -1;

  /// The head was shorter than the 97 B key block, i.e. a plaintext transfer.
  bool _plaintextMode = false;

  /// First unrecoverable data-integrity error of the current file. The write
  /// loop stops immediately and `_transferOne` tears the partial file down:
  /// ciphertext or an incomplete stream must never be registered as an export.
  Object? _fatalError;

  void _emit(ExportProgress p) {
    _progress = p;
    if (!_progressController.isClosed) _progressController.add(p);
  }

  void _log(String m) => debugPrint('[WiFiExport] $m');

  /// Whether the transfer that started at [runEpoch] has been cancelled.
  ///
  /// Compares the monotonic epoch as well as [_cancelled] so a cancelled
  /// coroutine still recognises its cancel after [openSoftAp] cleared the
  /// flag for a newer session.
  bool _cancelledSince(int runEpoch) => _cancelled || _cancelEpoch != runEpoch;

  /// Whether [token]'s attempt still owns the per-attempt instance fields.
  ///
  /// Value equality on `_requestedFileId` cannot distinguish a newer attempt
  /// for the same fileId; the monotonic token can.
  bool _ownsAttempt(int token) => _activeAttemptToken == token;

  /// Fail-closed guard for the publish path. Must be called before doing work
  /// that could commit a cancelled `.part`; after `rename` there is no
  /// cancellation check and no rollback (the committed file is kept).
  void _throwIfCancelledSince(int runEpoch) {
    if (_cancelledSince(runEpoch)) {
      throw StateError('已取消 Wi-Fi 导出');
    }
  }

  /// Generate Feishu-style credentials: SSID `WiFi-{ms}`, password `{ms}`.
  static ({String ssid, String password}) generateCredentials() {
    final ms = DateTime.now().millisecondsSinceEpoch;
    return (ssid: 'WiFi-$ms', password: '$ms');
  }

  /// Parse device 1A05 success payload (full frame offsets 9..14).
  static WifiEndpoint? parseWifiConfigPacket(
    DecodedPacket p, {
    required String ssid,
    required String password,
  }) {
    if (p.cmdType != RxCmd.transportType || p.cmdId != RxCmd.wifiConfigId) {
      return null;
    }
    if (!p.isSuccess) return null;
    // Prefer absolute offsets on full frame (WifiMessageDispatch).
    final data = p.raw;
    if (data.length < 15) return null;
    final ip =
        '${data[12] & 0xFF}.${data[11] & 0xFF}.${data[10] & 0xFF}.${data[9] & 0xFF}';
    final port = (data[13] & 0xFF) | ((data[14] & 0xFF) << 8);
    if (port <= 0 || port > 65535) return null;
    return WifiEndpoint(ssid: ssid, password: password, ip: ip, port: port);
  }

  /// Step 1–2: open SoftAP over BLE and wait for IP:port.
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    _cancelled = false;
    _cancelSignal = Completer<void>();
    final creds = generateCredentials();
    final s = ssid ?? creds.ssid;
    final pw = password ?? creds.password;

    _emit(
      ExportProgress(
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: s,
        password: pw,
      ),
    );

    await _bleSub?.cancel();
    _wifiConfigCompleter = Completer<WifiEndpoint>();
    _bleSub = blePackets.listen((pkt) {
      final ep = parseWifiConfigPacket(pkt, ssid: s, password: pw);
      if (ep != null && !(_wifiConfigCompleter?.isCompleted ?? true)) {
        _log('SoftAP ready: $ep');
        _wifiConfigCompleter!.complete(ep);
      } else if (pkt.cmdType == RxCmd.transportType &&
          pkt.cmdId == RxCmd.wifiConfigId &&
          !pkt.isSuccess) {
        if (!(_wifiConfigCompleter?.isCompleted ?? true)) {
          _wifiConfigCompleter!.completeError(
            StateError('设备拒绝 Wi‑Fi 配置（flag=${pkt.successFlag}）'),
          );
        }
      }
    });

    final frame = DeviceCommands.sendWifiConfig(ssid: s, password: pw);
    await bleWrite(frame);
    _log('Sent 1A05 SSID=$s');

    try {
      final ep = await _wifiConfigCompleter!.future.timeout(timeout);
      _emit(
        _progress.copyWith(
          phase: ExportPhase.awaitJoin,
          message: '设备热点启动中…',
          endpoint: ep,
          ssid: s,
          password: pw,
        ),
      );
      await _bleSub?.cancel();
      _bleSub = null;
      await onConfigured?.call();
      await Future.any<void>([
        Future<void>.delayed(startupDelay),
        _cancelSignal.future,
      ]);
      if (_cancelled) throw StateError('已取消 Wi-Fi 导出');
      _emit(_progress.copyWith(message: '设备热点已就绪，请加入「$s」'));
      return ep;
    } on TimeoutException catch (e) {
      _emit(
        _progress.copyWith(
          phase: ExportPhase.error,
          error: softApTimeoutMessage,
          message: '设备热点超时',
        ),
      );
      throw WifiExportFailure(softApTimeoutMessage, e);
    }
  }

  /// Step 4–6: after user joined SoftAP, pull [files] over WebSocket.
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    if (files.isEmpty) return const [];
    final runEpoch = _cancelEpoch;
    if (_cancelled) throw StateError('已取消 Wi-Fi 导出');
    final saved = <String>[];

    _emit(
      _progress.copyWith(
        phase: ExportPhase.connectingWs,
        message: '正在连接 WebSocket ${endpoint.displayEndpoint}…',
        endpoint: endpoint,
        totalFiles: files.length,
        currentFileIndex: 0,
        clearError: true,
      ),
    );

    try {
      await _connectWs(endpoint, useSsl: useSsl);
      _startUdpKeepalive(endpoint.ip);

      final outDir = await _exportDir();
      _log('Export dir: ${outDir.path}');

      for (var i = 0; i < files.length; i++) {
        if (_cancelledSince(runEpoch)) break;
        final f = files[i];
        _emit(
          _progress.copyWith(
            phase: ExportPhase.transferring,
            message: '正在传输 ${f.title}…',
            currentFileId: f.fileId,
            currentFileIndex: i,
            totalFiles: files.length,
            bytesReceived: 0,
            bytesExpected: f.payloadBytes,
          ),
        );
        final path = await _transferOne(f, outDir, runEpoch);
        if (path != null) {
          saved.add(path);
          _emit(
            _progress.copyWith(
              savedPaths: List.unmodifiable(saved),
              message: '已保存 ${p.basename(path)}',
              currentFileIndex: i + 1,
              bytesReceived: f.payloadBytes,
            ),
          );
        }
      }

      if (_cancelledSince(runEpoch)) return saved;

      // Close transfer session
      try {
        _ws?.sink.add('FINISH');
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 200));
      try {
        _ws?.sink.add(_buildTransferCompleteHex());
      } catch (_) {}
      // A cancel during the settle delay must not be reported as success.
      if (_cancelledSince(runEpoch)) return saved;

      _emit(
        _progress.copyWith(
          phase: ExportPhase.done,
          message: saved.isEmpty ? '未保存任何文件' : '已导出 ${saved.length} 个文件',
          currentFileIndex: files.length,
          savedPaths: List.unmodifiable(saved),
        ),
      );
      return saved;
    } catch (e) {
      if (_cancelledSince(runEpoch)) {
        _emit(
          _progress.copyWith(
            phase: ExportPhase.idle,
            message: '已取消导出',
            clearError: true,
          ),
        );
        return saved;
      }
      _emit(
        _progress.copyWith(
          phase: ExportPhase.error,
          message: '导出失败',
          // The raw exception (with its WebSocket/Socket details) stays in
          // `_log`; the UI only receives safe, actionable copy.
          error: wifiExportErrorText(e),
          savedPaths: List.unmodifiable(saved),
        ),
      );
      rethrow;
    } finally {
      await _teardownLink(closeDeviceWifi: true);
    }
  }

  Future<void> cancel() async {
    _cancelled = true;
    // Monotonic and never reset by openSoftAp: an in-flight transfer that is
    // still unwinding must see this cancel and must not publish its `.part`,
    // even if the next session already cleared [_cancelled].
    _cancelEpoch++;
    // Stop appending late slices immediately. The transfer coroutine still
    // closes its own sink and removes only its own `.part`.
    _acceptingSlices = false;
    if (!_cancelSignal.isCompleted) _cancelSignal.complete();
    if (!(_wifiConfigCompleter?.isCompleted ?? true)) {
      _wifiConfigCompleter!.completeError(StateError('cancelled'));
    }
    if (!(_fileDone?.isCompleted ?? true)) {
      _fileDone!.complete();
    }
    _emit(_progress.copyWith(phase: ExportPhase.idle, message: '已取消导出'));
    // UI cancellation must not wait for a pending TLS handshake, WebSocket
    // close frame, or BLE write after the Wi-Fi handoff dropped GATT.
    unawaited(
      _teardownLink(closeDeviceWifi: true).catchError((Object e) {
        _log('cancel cleanup: $e');
      }),
    );
  }

  Future<void> closeSoftApOnly() async {
    try {
      await bleWrite(DeviceCommands.closeWifiMode());
    } catch (e) {
      _log('closeWifiMode failed: $e');
    }
  }

  Future<Directory> _exportDir() => AppPaths.ensureExportsDirectory();

  Future<void> _connectWs(WifiEndpoint ep, {required bool useSsl}) async {
    // Match the Soundcore SDK: retry the configured protocol three times, two
    // seconds apart. Port 443 is WSS; falling back to plain WS only adds long
    // waits and predictable connection resets.
    final schemes = [useSsl ? 'wss' : 'ws'];
    Object? lastErr;
    for (final scheme in schemes) {
      for (var attempt = 1; attempt <= 3; attempt++) {
        if (_cancelled) throw StateError('cancelled');
        final url = '$scheme://${ep.ip}:${ep.port}';
        _log('WS connect $url attempt $attempt/3');
        _emit(
          _progress.copyWith(
            phase: ExportPhase.connectingWs,
            message: '正在连接 WebSocket ${ep.displayEndpoint}…（$attempt/3）',
          ),
        );
        WebSocketChannel? candidate;
        HttpClient? client;
        try {
          client = HttpClient();
          client.badCertificateCallback = (cert, host, port) => true;
          client.connectionTimeout = const Duration(seconds: 12);
          _wsClient = client;
          final socket = connectSdkWebSocket(url, client);
          candidate = IOWebSocketChannel(socket);
          _ws = candidate;
          await Future.any<void>([
            candidate.ready.timeout(webSocketReadyTimeout),
            _cancelSignal.future,
          ]);
          if (_cancelled) throw StateError('cancelled');
          _rxBuffer.clear();
          _wsSub = candidate.stream.listen(
            _onWsData,
            onError: (e) => _log('WS error: $e'),
            onDone: () => _log('WS closed'),
            cancelOnError: false,
          );
          _log('WS connected via $url');
          return;
        } catch (e) {
          lastErr = e;
          _log('WS $url attempt $attempt failed: $e');
          try {
            await candidate?.sink.close().timeout(const Duration(seconds: 1));
          } catch (_) {}
          client?.close(force: true);
          if (identical(_wsClient, client)) _wsClient = null;
          if (identical(_ws, candidate)) _ws = null;
          if (_cancelled) throw StateError('cancelled');
          if (attempt < 3) {
            await Future.any<void>([
              Future<void>.delayed(webSocketRetryDelay),
              _cancelSignal.future,
            ]);
            if (_cancelled) throw StateError('cancelled');
          }
        }
      }
    }
    throw StateError('WebSocket connect failed: $lastErr');
  }

  void _startUdpKeepalive(String ip) {
    () async {
      try {
        _udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        final addr = InternetAddress(ip);
        final payload = utf8.encode('soundcore-keep-alive-unicast');
        void ping() {
          try {
            _udp?.send(payload, addr, 32003);
          } catch (e) {
            _log('UDP ping fail: $e');
          }
        }

        ping();
        _udpTimer = Timer.periodic(const Duration(seconds: 2), (_) => ping());
      } catch (e) {
        _log('UDP keepalive unavailable: $e');
      }
    }();
  }

  void _onWsData(dynamic data) {
    if (data is String) {
      final t = data.trim();
      if (t.toUpperCase() == 'ACK' ||
          t.toUpperCase() == 'OK' ||
          t.toUpperCase() == 'PONG') {
        return;
      }
      // Some stacks may echo hex text; ignore short control strings.
      if (t.length < 20 && !t.startsWith('09')) {
        _log('WS text: $t');
        return;
      }
      // Hex-encoded binary frame as text
      try {
        final bytes = _hexToBytes(t);
        if (bytes != null) _ingestBytes(bytes);
      } catch (e) {
        _log('WS text parse: $e');
      }
      return;
    }
    if (data is List<int>) {
      _ingestBytes(data);
    } else if (data is Uint8List) {
      _ingestBytes(data);
    }
  }

  void _ingestBytes(List<int> chunk) {
    _rxBuffer.addAll(chunk);
    final packets = ProtocolFrame.processBuffer(_rxBuffer);
    for (final pkt in packets) {
      _handleTransportPacket(pkt);
    }
  }

  void _handleTransportPacket(DecodedPacket pkt) {
    if (pkt.cmdType != RxCmd.transportType &&
        pkt.cmdType != RxCmd.transportTypeAlt) {
      return;
    }

    final requested = _requestedFileId;
    if (requested == null) {
      // No file transfer is in flight. A late head/done/slice from the
      // previous file must not touch this file's decryptor or accounting.
      return;
    }

    if (_mismatchedHeadId != null) return;

    if (pkt.cmdId == RxCmd.fileHeadId) {
      final head = FileHeadInfo.parse(pkt);
      _log('File head: $head');
      if (head.errorCode != -1 && head.fileId != requested) {
        // Another file's head (seen while a recording is active): do not take
        // its key or slices for the requested file.
        _mismatchedHeadId = head.fileId;
        _log('File head id ${head.fileId} does not match $requested');
        if (!(_fileHead?.isCompleted ?? true)) {
          _fileHead!.complete(head);
        }
        return;
      }
      // Grow-only before any waiter observes it: the transfer waits for and
      // validates against the larger of manifest and head, so a smaller head
      // can never shrink (and truncate) the requirement.
      _growExpectedSize(head.fileSize);
      _setupDecryptor(head, pkt.raw);
      if (!(_fileHead?.isCompleted ?? true)) {
        _fileHead!.complete(head);
      }
      return;
    }

    if (pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId) {
      if (!_acceptingSlices) return;
      _writeSlices(pkt.raw);
      return;
    }

    if (pkt.cmdId == RxCmd.fileDoneId) {
      if (_ignoreDoneBeforeData) {
        // The previous file's 1A/0A can arrive after this file's request. It
        // has no file id, so it cannot be routed; dropping it while this file
        // still has zero slices is the only safe interpretation.
        _log(
          'Ignoring 1A0A before data for $_requestedFileId (late previous file)',
        );
        return;
      }
      _log('File done signal');
      if (!(_fileDone?.isCompleted ?? true)) {
        _fileDone!.complete();
      }
    }
  }

  /// The announced size may only grow: the manifest and each head are lower
  /// bounds, and accepting a smaller head would publish a truncated file.
  void _growExpectedSize(int headSize) {
    if (headSize <= 0) return;
    final announced = OfflineFileEntry.payloadBytesForHeadSize(headSize);
    if (announced <= _expectedSize) return;
    _expectedSize = announced;
    _emit(_progress.copyWith(bytesExpected: _expectedSize));
  }

  void _setupDecryptor(FileHeadInfo head, Uint8List raw) {
    _headReceived = true;
    final secret = AudioFileSecretKey.parseFrame(raw);
    if (secret == null) {
      // Anything shorter than 97 B has no key block, so it can only be a
      // plaintext transfer. The 0xbc marker is checked per slice.
      _plaintextMode = true;
      _decryptEnabled = false;
      _log('File head too short for keys — plaintext mode');
      return;
    }
    _plaintextMode = false;
    final id = '${secret.fileId}';
    _activeFileId = id;
    final ok = crypto.initFileDecrypt(
      fileId: id,
      encryptedFileKey: secret.encryptedFileKey,
      sessionNonce: secret.sessionNonce,
      nonce: secret.nonce,
    );
    _decryptEnabled = ok;
    if (!ok) {
      // A keyed head is a promise that the stream is ciphertext. Falling back
      // to raw bytes would save ciphertext under a `.opus` name.
      _rawFallbackChunks++;
      _failTransfer(StateError('无法解密文件 ${head.fileId} 的数据（文件密钥不可用），已放弃本次导出。'));
    } else {
      _log('Decrypt ready for file $id');
    }
  }

  void _failTransfer(Object error) {
    _fatalError ??= error;
    _log('Transfer aborted: $error');
    final done = _fileDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  void _writeSlices(Uint8List frame) {
    if (!_headReceived) {
      // Without this file's head the mode (plaintext vs ciphertext) is
      // unknowable. Writing anyway is how ciphertext used to become .opus.
      _failTransfer(StateError('未收到文件头，无法确认加密状态，已放弃本次导出。'));
      return;
    }
    // Layout after offset 9: repeated [seq u32 LE][flags u8][160 data][pad u8?]
    // Feishu processes 166-byte units while length allows.
    var i = 9;
    final fileId = _activeFileId;
    final expectedFrames = _expectedSize > 0
        ? _expectedSize ~/ OfflineFileEntry.payloadBytesPerFrame
        : 0;
    while (frame.length - i >= 165) {
      if (_fatalError != null || !_acceptingSlices) return;
      final seq = readU32Le(frame, i);
      i += 4;
      // flags
      i += 1;
      final dataEnd = i + 160;
      if (dataEnd > frame.length) break;
      final chunk = Uint8List.fromList(frame.sublist(i, dataEnd));
      i = dataEnd;
      // optional trailing pad byte in 166-unit stride
      if (i < frame.length) {
        i += 1;
      }

      Uint8List out = chunk;
      if (_decryptEnabled && fileId != null) {
        final plain = crypto.decryptChunk(
          fileId: fileId,
          sequence: seq,
          data: chunk,
        );
        if (plain == null) {
          _rawFallbackChunks++;
          _failTransfer(StateError('文件 $fileId 的切片解密失败，已放弃本次导出。'));
          return;
        }
        out = plain;
        _decryptedChunks++;
      } else {
        // Plaintext is only accepted from a short head, and every frame must
        // carry the Opus marker. A keyed head never reaches here (key init
        // failure fails the transfer), so ciphertext cannot masquerade as
        // plain.
        if (!_plaintextMode || chunk.isEmpty || chunk[0] != 0xbc) {
          // "Should decrypt but no decryptor": this is the raw-fallback case
          // that used to be silently written as .opus. Count it and fail.
          _rawFallbackChunks++;
          _failTransfer(StateError('文件数据未解密（缺少可用的文件密钥），已放弃本次导出。'));
          return;
        }
      }

      // A seq beyond the announced length is a protocol violation: with an
      // exact byte requirement it could otherwise slip past the total-length
      // check by displacing a missing frame.
      if (expectedFrames > 0 && seq >= expectedFrames) {
        _failTransfer(StateError('切片 $seq 超出文件长度（$expectedFrames 帧），已放弃本次导出。'));
        return;
      }
      // Duplicate handling happens after decryption/marker validation because
      // only the bytes that would be written matter. Identical retransmits are
      // dropped; a same-seq frame with different content keeps nothing and
      // fails closed instead of silently replacing audio.
      final hash = _frameHash(out);
      final previous = _seenSeqHashes[seq];
      if (previous != null) {
        if (previous == hash) continue;
        _failTransfer(StateError('切片 $seq 与已接收的内容不一致，已放弃本次导出。'));
        return;
      }
      if (seq != _lastSeq + 1) {
        _failTransfer(
          StateError('切片序号不连续（期望 ${_lastSeq + 1}，收到 $seq），已放弃本次导出。'),
        );
        return;
      }
      _seenSeqHashes[seq] = hash;
      _ignoreDoneBeforeData = false;
      // Keep only a bounded retransmit window; an older duplicate no longer
      // has a hash to compare, so the contiguity branch below rejects it
      // rather than accepting bytes we can no longer verify.
      if (seq >= _dedupWindowFrames) {
        _seenSeqHashes.remove(seq - _dedupWindowFrames);
      }
      _lastSeq = seq;

      _fileSink?.add(out);
      _sliceBytes += out.length;
      _emit(
        _progress.copyWith(
          bytesReceived: _sliceBytes,
          bytesExpected: _expectedSize > 0
              ? _expectedSize
              : _progress.bytesExpected,
        ),
      );
    }
  }

  /// Two independently seeded 32-bit hashes folded into one int. This is a
  /// retransmit detector, not a security boundary: the exact byte count plus
  /// contiguous `seq` coverage still gate publication.
  static int _frameHash(Uint8List bytes) {
    var h1 = 0x811c9dc5;
    var h2 = 0x01000193;
    for (final b in bytes) {
      h1 = ((h1 ^ b) * 0x01000193) & 0xFFFFFFFF;
      h2 = ((h2 + b) * 0x85ebca6b) & 0xFFFFFFFF;
    }
    return h1 * 0x100000000 + h2;
  }

  Future<String?> _transferOne(
    OfflineFileEntry file,
    Directory outDir,
    int runEpoch,
  ) async {
    final baseName = '${file.fileId}';
    final path = p.join(outDir.path, '$baseName.opus');
    final partPath = '$path.part';
    final partFile = File(partPath);
    // The final `.opus` is only produced by an atomic rename after the `.part`
    // passed every completeness check. Opening `path` here would truncate an
    // existing complete export before the retry proved itself.
    //
    // The attempt's sink and completer stay in locals: a cancelled attempt can
    // be unwinding while a newer session reassigns the instance fields, and it
    // must only flush/close/clear its own resources.
    final attemptSink = partFile.openWrite();
    final attemptDone = Completer<void>();
    final attemptToken = ++_attemptSeq;
    _activeAttemptToken = attemptToken;
    _fileSink = attemptSink;
    _sliceBytes = 0;
    _expectedSize = file.payloadBytes;
    _requestedFileId = file.fileId;
    _mismatchedHeadId = null;
    _fileHead = Completer<FileHeadInfo>();
    _fileDone = attemptDone;
    _activeFileId = '${file.fileId}';
    _decryptEnabled = crypto.hasFileDecryptor(_activeFileId!);
    _decryptedChunks = 0;
    _rawFallbackChunks = 0;
    _headReceived = false;
    _plaintextMode = false;
    _fatalError = null;
    _acceptingSlices = true;
    _ignoreDoneBeforeData = true;
    _seenSeqHashes.clear();
    _lastSeq = -1;

    try {
      // Match Feishu WiFiWebSocketManager.buildFileHeaderRequestCommand:
      // fixed 18-byte frame hex (no trailing checksum byte; last payload = 0x1B).
      final reqHex = _buildFileHeaderRequestHex(
        fileId: file.fileId,
        transferredSize: 0,
      );
      _ws?.sink.add(reqHex);
      _log('Requested file ${file.fileId}');

      // Wait for header (optional — some firmwares stream immediately). Race
      // it against done/fatal so a stream that never sends a head fails closed
      // as soon as its first unverifiable slice arrives, not 20 s later.
      try {
        final head = await Future.any<FileHeadInfo?>([
          _fileHead!.future,
          attemptDone.future.then<FileHeadInfo?>((_) => null),
        ]).timeout(const Duration(seconds: 20));
        _throwIfMismatchedHead(file.fileId);
        if (head != null) {
          if (head.errorCode != 0 && head.errorCode != 0xFF) {
            // Feishu treats code 1 = not exists, 2 = local error, 3 = already complete
            if (head.errorCode == 1) {
              throw StateError('设备上找不到文件 ${file.fileId}');
            }
            if (head.errorCode == 3) {
              _log('File already complete on device side');
            }
          }
          // Grow-only, exactly like the packet handler: the manifest and the
          // head are both lower bounds, and this path must not shrink it.
          _growExpectedSize(head.fileSize);
        }
      } on TimeoutException {
        _log('No file header in 20s — still waiting for slices/done');
      }

      // Wait for completion: either 1A0A or the exact announced byte count.
      // `_expectedSize` is the grow-only max, so this waits for the same value
      // the completion check below uses.
      final deadline = DateTime.now().add(
        Duration(seconds: 30 + (_expectedSize ~/ 8000).clamp(10, 600)),
      );
      while (!_cancelledSince(runEpoch) &&
          DateTime.now().isBefore(deadline)) {
        if (_mismatchedHeadId != null) break;
        if (_fatalError != null) break;
        if (attemptDone.isCompleted) break;
        if (_expectedSize > 0 && _sliceBytes >= _expectedSize) break;
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      // Stop accepting slices before validating: queued/late tail frames must
      // not mutate the accounting the checks below are about to verify. Only
      // the attempt that still owns the fields may flip this; an older
      // coroutine unwinding after a newer attempt started must not freeze the
      // new attempt's slice intake.
      if (_ownsAttempt(attemptToken)) _acceptingSlices = false;
      // A cancel that woke the wait (cancel() completes `_fileDone`) is not a
      // device done: never verify or publish the `.part` of a cancelled file.
      _throwIfCancelledSince(runEpoch);
      _throwIfMismatchedHead(file.fileId);
      final fatal = _fatalError;
      if (fatal != null) throw fatal;

      if (_sliceBytes == 0) {
        throw StateError(
          '未收到文件 ${file.fileId} 的数据。'
          '请确认已加入 SoftAP ${_progress.ssid ?? ""}。',
        );
      }

      // A done signal is not a byte count. The only local-completeness
      // contract is: exact length against the grow-only max of manifest/head
      // AND every seq in [0, expectedFrames) was accepted in order. A smaller
      // head can no longer shrink the requirement, a gap cannot be hidden by
      // an equal total, and a duplicate cannot pad the count. Acceptance
      // already requires seq == _lastSeq + 1 starting at 0, so [_lastSeq]
      // alone proves contiguous coverage even after old hashes are evicted.
      final requiredBytes = _expectedSize;
      if (requiredBytes <= 0) {
        throw StateError(
          '无法确认文件 ${file.fileId} 的长度（清单与文件头都未给出大小），'
          '已放弃本次导出。',
        );
      }
      final expectedFrames =
          requiredBytes ~/ OfflineFileEntry.payloadBytesPerFrame;
      final contiguous = expectedFrames > 0 && _lastSeq == expectedFrames - 1;
      if (_sliceBytes != requiredBytes || !contiguous) {
        throw StateError(
          '未接收完整文件 ${file.fileId}（$_sliceBytes/$requiredBytes 字节，'
          '${_lastSeq + 1}/$expectedFrames 帧），已放弃本次导出。',
        );
      }

      // Consume the device's 1A/0A while this file's completer is still the
      // active one. If it arrives after the next request, it would be
      // indistinguishable from that file's done (the frame has no file id).
      if (!attemptDone.isCompleted) {
        _deviceDoneGraceWaits++;
        await attemptDone.future.timeout(fileDoneGrace, onTimeout: () {});
        if (!attemptDone.isCompleted) {
          _log(
            'No 1A0A within ${fileDoneGrace.inMilliseconds}ms for ${file.fileId}',
          );
        }
      }
      // The grace wait is where a cancel lands when the bytes are already
      // complete but the device has not sent 1A/0A. Check before flushing so a
      // cancelled attempt does no further I/O on its `.part`.
      _throwIfCancelledSince(runEpoch);
      await attemptSink.flush();
      await attemptSink.close();
      if (identical(_fileSink, attemptSink)) _fileSink = null;

      // Verify what actually reached disk before publishing it.
      _throwIfCancelledSince(runEpoch);
      final length = await partFile.length();
      if (length != requiredBytes) {
        throw StateError(
          '未接收完整文件 ${file.fileId}（$length/$requiredBytes 字节），'
          '已放弃本次导出。',
        );
      }
      // Last cancel check before the commit point. Once `rename` starts the
      // export is committed and is never rolled back or deleted.
      _throwIfCancelledSince(runEpoch);
      await partFile.rename(path);

      _log(
        'Saved ${_decryptedChunks > 0 ? 'decrypted $_decryptedChunks chunks' : 'plaintext'}'
        '$_sliceBytes B → $path',
      );
      if (_ownsAttempt(attemptToken) && _activeFileId != null) {
        crypto.clearFile(_activeFileId!);
      }
      return path;
    } catch (e) {
      final ownsAttempt = _ownsAttempt(attemptToken);
      if (ownsAttempt) _acceptingSlices = false;
      try {
        await attemptSink.close();
      } catch (_) {}
      if (identical(_fileSink, attemptSink)) _fileSink = null;
      if (ownsAttempt && _rawFallbackChunks > 0) {
        _log(
          'Refused $_rawFallbackChunks undecryptable chunk(s) for '
          '${file.fileId}',
        );
      }
      // A failed attempt may only remove its own `.part`. An existing `.opus`
      // is a previous complete export (or a foreign file) and is never touched
      // here — a failed retry must leave it byte-identical. The token check
      // also covers a newer attempt for the same fileId: it owns the same
      // path and its `.part` must survive this attempt's unwind.
      if (ownsAttempt) {
        try {
          if (await partFile.exists()) await partFile.delete();
        } catch (_) {}
      }
      // Clear only this attempt's decryptor: after a newer session started,
      // the instance fields — including `_activeFileId`, which is only the
      // fileId string — may already belong to it.
      if (ownsAttempt && _activeFileId != null) {
        crypto.clearFile(_activeFileId!);
      }
      rethrow;
    } finally {
      if (_ownsAttempt(attemptToken)) {
        _acceptingSlices = false;
        _requestedFileId = null;
        _activeAttemptToken = null;
      }
    }
  }

  void _throwIfMismatchedHead(int requestedId) {
    final headId = _mismatchedHeadId;
    if (headId == null) return;
    throw StateError(
      '设备返回了其他文件 ($headId) 的数据，而不是 $requestedId。'
      '请在录音结束后重试。',
    );
  }

  /// Feishu hex text for file header request (18 bytes, no separate checksum).
  static String _buildFileHeaderRequestHex({
    required int fileId,
    required int transferredSize,
  }) {
    final bytes = <int>[
      0x08,
      0xEE,
      0x00,
      0x00,
      0x00,
      0x1A,
      0x07,
      0x12,
      0x00,
      ...u32Le(transferredSize),
      ...u32Le(fileId),
      0x1B,
    ];
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Feishu transfer-complete (1A0A) as hex text.
  static String _buildTransferCompleteHex() {
    final body = <int>[
      0x08,
      0xEE,
      0x00,
      0x00,
      0x00,
      0x1A,
      0x0A,
      0x0B,
      0x00,
      0x01,
    ];
    var sum = 0;
    for (final b in body) {
      sum = (sum + b) & 0xFF;
    }
    body.add(sum);
    return body.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static Uint8List? _hexToBytes(String hex) {
    final cleaned = hex.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    if (cleaned.length < 20 || cleaned.length.isOdd) return null;
    final out = Uint8List(cleaned.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  Future<void> _teardownLink({required bool closeDeviceWifi}) async {
    _udpTimer?.cancel();
    _udpTimer = null;
    try {
      _udp?.close();
    } catch (_) {}
    _udp = null;

    final wsSub = _wsSub;
    _wsSub = null;
    final ws = _ws;
    _ws = null;
    final wsClient = _wsClient;
    _wsClient = null;
    // Force-closing the client interrupts a pending DNS/TCP/TLS handshake.
    wsClient?.close(force: true);
    try {
      await wsSub?.cancel().timeout(const Duration(seconds: 1));
    } catch (_) {}
    try {
      await ws?.sink.close().timeout(const Duration(seconds: 1));
    } catch (_) {}

    if (closeDeviceWifi) {
      try {
        // No outer timeout: the deadline belongs to the single writer
        // (wire arbiter / `_writeStreaming`) so a timed-out frame is removed
        // from its queue instead of being written later by a racing future.
        await bleWrite(DeviceCommands.closeWifiMode());
      } catch (e) {
        _log('closeWifiMode: $e');
      }
    }

    await _bleSub?.cancel();
    _bleSub = null;
  }

  Future<void> dispose() async {
    await cancel();
    await _progressController.close();
  }
}

class FileHeadInfo {
  FileHeadInfo({
    required this.fileId,
    required this.fileSize,
    this.errorCode = 0,
    this.hasKeys = false,
  });

  final int fileId;
  final int fileSize;
  final int errorCode;
  final bool hasKeys;

  /// From full frame: timestamp @9, size @13, error @95 when long enough.
  factory FileHeadInfo.parse(DecodedPacket p) {
    final raw = p.raw;
    if (raw.length < 17) {
      return FileHeadInfo(fileId: 0, fileSize: 0, errorCode: -1);
    }
    final fileId = readU32Le(raw, 9);
    final fileSize = readU32Le(raw, 13);
    var err = 0;
    if (raw.length > 95) {
      err = raw[95] & 0xFF;
    }
    return FileHeadInfo(
      fileId: fileId,
      fileSize: fileSize,
      errorCode: err,
      hasKeys: raw.length >= 97,
    );
  }

  @override
  String toString() =>
      'FileHeadInfo(id=$fileId, size=$fileSize, err=$errorCode, keys=$hasKeys)';
}
