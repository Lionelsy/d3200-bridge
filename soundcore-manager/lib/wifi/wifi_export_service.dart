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
import 'wifi_auto_join.dart';
import 'wifi_export_error.dart';
import 'wifi_export_journal.dart';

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
    WifiExportJournalStore? journal,
    this.autoJoiner,
    this.autoJoinHotspot = false,
    this.autoJoinTimeout = const Duration(seconds: 25),
    this.autoJoinCapabilityTimeout = const Duration(seconds: 3),
    this.autoJoinRestoreTimeout = const Duration(seconds: 5),
  }) : crypto = crypto ?? DeviceCrypto(),
       journal = journal ?? WifiExportJournalStore();

  final Stream<DecodedPacket> blePackets;
  final Future<void> Function(List<int> frame) bleWrite;
  final DeviceCrypto crypto;
  final WifiExportJournalStore journal;

  /// Narrow platform seam for automatic hidden-hotspot association, or null
  /// when auto-join is unavailable.
  final WifiAutoJoiner? autoJoiner;

  /// Whether [autoJoiner] should be used during [openSoftAp]. Mutable so the
  /// caller can synchronize a user setting without recreating the service.
  bool autoJoinHotspot;

  /// Upper bound for waiting on [WifiAutoJoiner.joinHidden].
  final Duration autoJoinTimeout;

  /// Upper bound for checking [WifiAutoJoiner.canAutoJoin].
  final Duration autoJoinCapabilityTimeout;

  /// Upper bound for waiting on [WifiAutoJoiner.restorePrevious].
  final Duration autoJoinRestoreTimeout;

  /// How long to wait for the device's 1A/0A after a file's byte count is
  /// complete. The device can send it late; if the next file's request goes
  /// out first, that stale done would complete the next file's completer
  /// before any of its data arrives. Tests shorten this.
  final Duration fileDoneGrace;

  /// Soundcore SDK default `wifiConnectionDelayMS` for D3200 SoftAP startup.
  static const softApStartupDelay = Duration(seconds: 10);
  static const webSocketReadyTimeout = Duration(seconds: 6);
  static const webSocketRetryDelay = Duration(milliseconds: 500);
  static const Duration softApProbeInterval = Duration(milliseconds: 1500);
  static const Duration softApProbeTimeout = Duration(minutes: 2);
  static const Duration _journalIoTimeout = Duration(seconds: 2);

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

  /// Set when the live WebSocket closes or errors on its own while a transfer
  /// session is still running. The handler wakes the per-file wait so a lost
  /// SoftAP link fails the export instead of leaving it stuck until the
  /// per-file deadline. Reset at the start of every [transferFiles] run.
  WifiExportFailure? _linkLostError;

  /// Monotonic cancel generation, never reset by [openSoftAp].
  ///
  /// [_cancelled] alone is session-wide: [openSoftAp] clears it for the next
  /// export while a cancelled `transferFiles` may still be unwinding, and that
  /// old coroutine must not publish its `.part`. Every publish decision
  /// compares against the epoch captured when the transfer started.
  int _cancelEpoch = 0;
  Completer<void> _cancelSignal = Completer<void>();
  WifiExportPlan? _plan;

  /// Monotonic export session token. Each [openSoftAp] or direct transfer
  /// claims one; old coroutines compare their captured token before mutating
  /// progress, link resources, auto-join state or the journal.
  int _sessionSeq = 0;
  int _activeSessionToken = 0;

  /// Session token of [openSoftAp] not yet claimed by a transfer.
  int? _openSoftApTransferToken;

  /// Session token that owns the current WS/UDP link resources.
  int? _linkOwnerToken;

  /// Session token that owns the current BLE 1A05 subscription.
  int? _bleSubOwnerToken;

  /// Session token for which `closeWifiMode` was already issued.
  int? _deviceWifiCloseIssuedFor;

  /// Session token that owns [_autoJoinActive].
  int? _autoJoinOwnerToken;

  /// FIFO tail protecting journal read/write/clear operations from stale
  /// session writes and interleaving. `discardPendingBatch` clears directly
  /// (guarded by [_planEpoch]) so a gated in-flight write cannot block a
  /// user discard.
  Future<void> _journalTail = Future<void>.value();

  /// Monotonic generation of the in-memory plan.
  ///
  /// Both [_seedPlan] and [discardPendingBatch] advance it; [_recordCommit]
  /// captures it before writing the journal so an older write that completes
  /// after a discard cannot resurrect `_plan`.
  int _planEpoch = 0;

  /// Generation whose journal [discardPendingBatch] cleared successfully, or
  /// null when the latest plan boundary was not a completed discard.
  int? _discardedEpoch;
  bool _autoJoinActive = false;
  int _autoJoinAttempt = 0;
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

  /// Publishes progress only while [token] still owns the latest session.
  void _emitForSession(int token, ExportProgress p) {
    if (!_isLatestSession(token)) return;
    _emit(p);
  }

  bool _isLatestSession(int token) => _activeSessionToken == token;

  bool _sessionEnded(int runEpoch, int token) =>
      _cancelledSince(runEpoch) || !_isLatestSession(token);

  void _throwIfSessionEnded(int runEpoch, int token) {
    if (_sessionEnded(runEpoch, token)) {
      throw StateError('已取消 Wi-Fi 导出');
    }
  }

  void _log(String m) => debugPrint('[WiFiExport] $m');

  /// Starts a new session, invalidates the previous cancel signal and detaches
  /// resources owned by the previous session so its late teardown cannot touch
  /// the new one. Runs synchronously before any await in [openSoftAp] or a
  /// direct transfer.
  int _beginSession() {
    final previousSignal = _cancelSignal;
    _cancelSignal = Completer<void>();
    if (!previousSignal.isCompleted) previousSignal.complete();
    // Wake a previous session waiting for 1A05 immediately instead of letting
    // it linger until its own timeout; its waiter observes the superseded
    // token and aborts without publishing progress or running onConfigured.
    final previousConfig = _wifiConfigCompleter;
    _wifiConfigCompleter = null;
    if (previousConfig != null && !previousConfig.isCompleted) {
      previousConfig.completeError(StateError('已取消 Wi-Fi 导出'));
    }
    final token = ++_sessionSeq;
    _activeSessionToken = token;
    _openSoftApTransferToken = null;
    _acceptingSlices = false;
    _detachPreviousSessionResources(token);
    return token;
  }

  void _detachPreviousSessionResources(int newToken) {
    if (_linkOwnerToken != null && _linkOwnerToken != newToken) {
      final oldTimer = _udpTimer;
      _udpTimer = null;
      final oldUdp = _udp;
      _udp = null;
      final oldWsSub = _wsSub;
      _wsSub = null;
      final oldWs = _ws;
      _ws = null;
      final oldClient = _wsClient;
      _wsClient = null;
      _linkOwnerToken = null;
      oldTimer?.cancel();
      try {
        oldUdp?.close();
      } catch (_) {}
      oldClient?.close(force: true);
      if (oldWsSub != null) {
        unawaited(
          oldWsSub
              .cancel()
              .timeout(const Duration(seconds: 1))
              .catchError((Object e) {
                _log('detach wsSub failed: ${e.runtimeType}');
              }),
        );
      }
      if (oldWs != null) {
        unawaited(
          oldWs.sink
              .close()
              .timeout(const Duration(seconds: 1))
              .catchError((Object e) {
                _log('detach ws sink failed: ${e.runtimeType}');
              }),
        );
      }
    }
    if (_bleSubOwnerToken != null && _bleSubOwnerToken != newToken) {
      final oldSub = _bleSub;
      _bleSub = null;
      _bleSubOwnerToken = null;
      if (oldSub != null) {
        unawaited(
          oldSub.cancel().catchError((Object e) {
            _log('detach bleSub failed: ${e.runtimeType}');
          }),
        );
      }
    }
    final done = _fileDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Whether the transfer that started at [runEpoch] has been cancelled.
  ///
  /// Compares the monotonic epoch as well as [_cancelled] so a cancelled
  /// coroutine still recognises its cancel after [openSoftAp] cleared the
  /// flag for a newer session.
  bool _cancelledSince(int runEpoch) => _cancelled || _cancelEpoch != runEpoch;

  bool get _softApWaitPhaseEnded {
    final phase = _progress.phase;
    return phase == ExportPhase.connectingWs ||
        phase == ExportPhase.transferring ||
        phase == ExportPhase.closing ||
        phase == ExportPhase.done ||
        phase == ExportPhase.error;
  }

  /// Whether [token]'s attempt still owns the per-attempt instance fields.
  ///
  /// Value equality on `_requestedFileId` cannot distinguish a newer attempt
  /// for the same fileId; the monotonic token can.
  bool _ownsAttempt(int token) => _activeAttemptToken == token;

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
    final token = _beginSession();
    _openSoftApTransferToken = token;
    final runEpoch = _cancelEpoch;
    final signal = _cancelSignal;
    final creds = generateCredentials();
    final s = ssid ?? creds.ssid;
    final pw = password ?? creds.password;

    _emitForSession(
      token,
      ExportProgress(
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: s,
        password: pw,
      ),
    );

    final configCompleter = Completer<WifiEndpoint>();
    _wifiConfigCompleter = configCompleter;
    // A device rejection can complete the completer while [bleWrite] is still
    // in flight, i.e. before the wait below starts listening. Attaching the
    // handler now keeps that rejection from being reported as an uncaught zone
    // error; it is rethrown to the caller instead.
    Object? configFailure;
    final configured = configCompleter.future.then<WifiEndpoint?>(
      (ep) => ep,
      onError: (Object error) {
        configFailure = error;
        return null;
      },
    );
    final subscription = blePackets.listen((pkt) {
      if (!_isLatestSession(token)) return;
      final ep = parseWifiConfigPacket(pkt, ssid: s, password: pw);
      if (ep != null && !configCompleter.isCompleted) {
        _log('SoftAP ready: $ep');
        configCompleter.complete(ep);
      } else if (pkt.cmdType == RxCmd.transportType &&
          pkt.cmdId == RxCmd.wifiConfigId &&
          !pkt.isSuccess) {
        if (!configCompleter.isCompleted) {
          configCompleter.completeError(
            StateError('设备拒绝 Wi‑Fi 配置（flag=${pkt.successFlag}）'),
          );
        }
      }
    });
    _bleSub = subscription;
    _bleSubOwnerToken = token;
    var succeeded = false;

    try {
      final frame = DeviceCommands.sendWifiConfig(ssid: s, password: pw);
      await bleWrite(frame);
      _throwIfSessionEnded(runEpoch, token);
      _log('Sent 1A05 SSID=$s');

      try {
        final ep = await configured.timeout(timeout);
        if (_sessionEnded(runEpoch, token)) {
          if (_cancelledSince(runEpoch)) {
            throw StateError('已取消 Wi-Fi 导出');
          }
          // A newer session woke this stale 1A05 wait early. Keep the same
          // timeout classification the caller would have seen on timeout, but
          // never publish an error over the newer session.
          throw WifiExportFailure(
            softApTimeoutMessage,
            configFailure ?? StateError('已取消 Wi-Fi 导出'),
          );
        }
        if (ep == null) {
          throw configFailure ?? StateError('设备未返回 Wi‑Fi 配置');
        }
        _emitForSession(
          token,
          _progress.copyWith(
            phase: ExportPhase.awaitJoin,
            message: '设备热点启动中…',
            endpoint: ep,
            ssid: s,
            password: pw,
          ),
        );
        if (identical(_bleSub, subscription)) {
          _bleSub = null;
          if (_bleSubOwnerToken == token) _bleSubOwnerToken = null;
          await subscription.cancel();
        }
        _throwIfSessionEnded(runEpoch, token);
        await onConfigured?.call();
        _throwIfSessionEnded(runEpoch, token);
        await Future.any<void>([
          Future<void>.delayed(startupDelay),
          signal.future,
        ]);
        _throwIfSessionEnded(runEpoch, token);
        if (!_autoJoinActive && (autoJoiner == null || !autoJoinHotspot)) {
          _emitForSession(
            token,
            _progress.copyWith(message: '设备热点已就绪，请加入「$s」'),
          );
          succeeded = true;
          return ep;
        }
        final String message;
        try {
          message = await _autoJoinSoftAp(s, pw, runEpoch, token);
        } on StateError {
          // A newer session superseded this attempt while auto-join was
          // pending. Its own caller still gets the SoftAP endpoint, while
          // every device/progress side effect stays with the newer session.
          if (!_cancelledSince(runEpoch) && !_isLatestSession(token)) {
            return ep;
          }
          rethrow;
        }
        _throwIfSessionEnded(runEpoch, token);
        _emitForSession(token, _progress.copyWith(message: message));
        succeeded = true;
        return ep;
      } on TimeoutException catch (e) {
        if (_sessionEnded(runEpoch, token)) {
          // A stale session must still fail its own caller with the timeout
          // classification, but never publish an error over the newer session.
          throw WifiExportFailure(softApTimeoutMessage, e);
        }
        _emitForSession(
          token,
          _progress.copyWith(
            phase: ExportPhase.error,
            error: softApTimeoutMessage,
            message: '设备热点超时',
          ),
        );
        throw WifiExportFailure(softApTimeoutMessage, e);
      }
    } finally {
      // Every exit — success, 1A05 timeout, device rejection, BLE write
      // failure — drops this call's own 1A05 listener. An older session's
      // cleanup must never cancel a newer session's subscription.
      if (identical(_wifiConfigCompleter, configCompleter)) {
        _wifiConfigCompleter = null;
      }
      if (identical(_bleSub, subscription)) {
        _bleSub = null;
        if (_bleSubOwnerToken == token) _bleSubOwnerToken = null;
        await subscription.cancel();
      }
      if (!succeeded && _openSoftApTransferToken == token) {
        _openSoftApTransferToken = null;
      }
    }
  }

  /// Step 4–6: after user joined SoftAP, pull [files] over WebSocket.
  ///
  /// The batch is backed by a resumable journal. A plan is persisted before
  /// any device request, completed files are skipped without touching disk,
  /// and the journal is cleared only when every planned file is committed.
  /// Returns every complete file path in plan order at the end of this run,
  /// including files committed by an earlier run.
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    if (files.isEmpty) return const [];
    if (_cancelled) throw StateError('已取消 Wi-Fi 导出');
    final pending = _openSoftApTransferToken;
    final int token;
    if (pending != null && _isLatestSession(pending)) {
      token = pending;
      _openSoftApTransferToken = null;
    } else {
      token = _beginSession();
      _openSoftApTransferToken = null;
    }
    return _transferFiles(
      endpoint: endpoint,
      files: files,
      useSsl: useSsl,
      sessionToken: token,
    );
  }

  Future<List<String>> _transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    required bool useSsl,
    required int sessionToken,
  }) async {
    final runEpoch = _cancelEpoch;
    final signal = _cancelSignal;
    _throwIfSessionEnded(runEpoch, sessionToken);
    _linkLostError = null;
    final saved = <String>[];

    _emitForSession(
      sessionToken,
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
      final outDir = await _exportDir();
      if (_sessionEnded(runEpoch, sessionToken)) return saved;
      final plan = await _seedPlan(
        files,
        outDir,
        sessionToken: sessionToken,
      );
      if (_sessionEnded(runEpoch, sessionToken)) return saved;

      if (plan.remainingCount == 0) {
        await _clearJournalQuiet(sessionToken: sessionToken);
        if (_sessionEnded(runEpoch, sessionToken)) {
          return plan.committedPaths;
        }
        _plan = null;
        final paths = plan.committedPaths;
        _emitForSession(
          sessionToken,
          _progress.copyWith(
            phase: ExportPhase.done,
            message: paths.isEmpty ? '未保存任何文件' : '已导出 ${paths.length} 个文件',
            currentFileIndex: files.length,
            totalFiles: files.length,
            savedPaths: List.unmodifiable(paths),
            clearError: true,
          ),
        );
        return paths;
      }

      await _connectWs(
        endpoint,
        useSsl: useSsl,
        runEpoch: runEpoch,
        sessionToken: sessionToken,
        signal: signal,
      );
      await _startUdpKeepalive(
        endpoint.ip,
        runEpoch,
        sessionToken: sessionToken,
      );

      _log('Export dir: ${outDir.path}');
      final planned = <int, WifiExportPlanItem>{
        for (final item in plan.items) item.fileId: item,
      };

      for (var i = 0; i < files.length; i++) {
        if (_sessionEnded(runEpoch, sessionToken)) break;
        // A close between two files leaves no in-flight waiter to wake; fail
        // the batch here rather than sending a request into a dead channel.
        final linkLost = _linkLostError;
        if (linkLost != null) throw linkLost;
        final f = files[i];
        final item = planned[f.fileId];
        if (item == null) {
          _log('Skipping ${f.fileId}: entry has no resumable payload');
          continue;
        }
        if (item.isCommitted) {
          final path = plan.pathFor(item.fileId);
          saved.add(path);
          _emitForSession(
            sessionToken,
            _progress.copyWith(
              phase: ExportPhase.transferring,
              message: '已保存 ${p.basename(path)}',
              currentFileId: item.fileId,
              currentFileIndex: i + 1,
              totalFiles: files.length,
              bytesReceived: item.payloadBytes,
              bytesExpected: item.payloadBytes,
              savedPaths: List.unmodifiable(saved),
            ),
          );
          continue;
        }
        _emitForSession(
          sessionToken,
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
        final path = await _transferOne(
          f,
          outDir,
          runEpoch,
          sessionToken: sessionToken,
        );
        if (path != null) {
          saved.add(path);
          _emitForSession(
            sessionToken,
            _progress.copyWith(
              savedPaths: List.unmodifiable(saved),
              message: '已保存 ${p.basename(path)}',
              currentFileIndex: i + 1,
              bytesReceived: f.payloadBytes,
            ),
          );
        }
      }

      if (_sessionEnded(runEpoch, sessionToken)) return saved;

      if (_plan != null && _plan!.remainingCount == 0) {
        await _clearJournalQuiet(sessionToken: sessionToken);
        if (_sessionEnded(runEpoch, sessionToken)) return saved;
        _plan = null;
      }
      if (_sessionEnded(runEpoch, sessionToken)) return saved;

      // Close transfer session. Only the latest session may write to its link.
      if (_isLatestSession(sessionToken)) {
        try {
          _ws?.sink.add('FINISH');
        } catch (_) {}
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_sessionEnded(runEpoch, sessionToken)) return saved;
      if (_isLatestSession(sessionToken)) {
        try {
          _ws?.sink.add(_buildTransferCompleteHex());
        } catch (_) {}
      }
      // A cancel during the settle delay must not be reported as success.
      if (_sessionEnded(runEpoch, sessionToken)) return saved;

      _emitForSession(
        sessionToken,
        _progress.copyWith(
          phase: ExportPhase.done,
          message: saved.isEmpty ? '未保存任何文件' : '已导出 ${saved.length} 个文件',
          currentFileIndex: files.length,
          savedPaths: List.unmodifiable(saved),
        ),
      );
      return saved;
    } catch (e) {
      if (_sessionEnded(runEpoch, sessionToken)) {
        if (_isLatestSession(sessionToken) && _cancelledSince(runEpoch)) {
          _emit(
            _progress.copyWith(
              phase: ExportPhase.idle,
              message: '已取消导出',
              clearError: true,
            ),
          );
        }
        return saved;
      }
      _emitForSession(
        sessionToken,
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
      final teardown = _teardownLink(
        closeDeviceWifi: true,
        sessionToken: sessionToken,
      );
      await _restoreAutoJoin(sessionToken: sessionToken);
      await teardown;
    }
  }

  /// Snapshot of a resumable batch that still has remaining work.
  ///
  /// Never throws. A read failure or timeout logs one content-free category
  /// line and returns null without deleting the journal, creating directories
  /// or writing anything. Completed entries are only kept when the recorded
  /// length matches the plan's required length and the file on disk. A plan
  /// whose files are all complete is cleared and reported as null.
  Future<WifiExportPlan?> pendingBatch() async {
    final token = _activeSessionToken;
    final runEpoch = _cancelEpoch;
    bool stale() => !_isLatestSession(token) || _cancelEpoch != runEpoch;
    try {
      final source = _plan ?? await _loadJournal();
      if (source == null || stale()) return null;
      final items = <WifiExportPlanItem>[];
      for (final item in source.items) {
        var committed = item.committedBytes;
        if (committed != null) {
          final lengthOk =
              committed == item.payloadBytes &&
              await _lengthOrNull(
                    p.join(source.targetDir, '${item.fileId}.opus'),
                  ) ==
                  committed;
          if (stale()) return null;
          if (!lengthOk) committed = null;
        }
        items.add(
          WifiExportPlanItem(
            fileId: item.fileId,
            payloadBytes: item.payloadBytes,
            committedBytes: committed,
          ),
        );
      }
      final trimmed = WifiExportPlan(targetDir: source.targetDir, items: items);
      if (trimmed.remainingCount == 0) {
        if (stale()) return null;
        await _clearJournalQuiet(sessionToken: token, runEpoch: runEpoch);
        if (!stale() && identical(_plan, source)) _plan = null;
        return null;
      }
      return stale() ? null : trimmed;
    } catch (e) {
      _log('Pending batch query failed: ${e.runtimeType}');
      return null;
    }
  }

  /// Continue the interrupted batch using the endpoint from this session's
  /// [openSoftAp]. Fails without requests when no endpoint is known.
  Future<List<String>> continuePendingBatch() async {
    final endpoint = _progress.endpoint;
    if (endpoint == null) {
      throw const WifiExportFailure(softApTimeoutMessage);
    }
    return continuePendingBatchTo(endpoint);
  }

  /// Continue the interrupted batch against an explicit [endpoint].
  ///
  /// Returns an empty list without connecting when there is no remaining
  /// plan. Completed files are skipped by [transferFiles].
  Future<List<String>> continuePendingBatchTo(
    WifiEndpoint endpoint, {
    bool useSsl = true,
  }) async {
    final runEpoch = _cancelEpoch;
    final pending = _openSoftApTransferToken;
    final token = (pending != null && _isLatestSession(pending))
        ? pending
        : _beginSession();
    final plan = await pendingBatch();
    if (plan == null) return const [];
    _throwIfSessionEnded(runEpoch, token);
    if (_openSoftApTransferToken == token) {
      _openSoftApTransferToken = null;
    }
    return _transferFiles(
      endpoint: endpoint,
      files: [for (final item in plan.items) item.entry],
      useSsl: useSsl,
      sessionToken: token,
    );
  }

  /// Discard the persisted resume plan without cancelling any in-flight
  /// transfer and without deleting any exported file or `.part` file.
  ///
  /// [_plan] is cleared first; if clearing the journal fails, the error is
  /// rethrown and the journal may still exist so a later [pendingBatch] can
  /// see it again. Calling this while a transfer is in flight makes that
  /// run's remaining commits skip journal bookkeeping, and an in-flight
  /// journal write from the discarded plan can neither restore `_plan` nor
  /// leave the journal recreated; files already on disk stay untouched.
  Future<void> discardPendingBatch() async {
    _plan = null;
    final epoch = ++_planEpoch;
    _discardedEpoch = null;
    await journal.clear().timeout(_journalIoTimeout);
    if (_planEpoch == epoch) _discardedEpoch = epoch;
  }

  /// Poll for the device SoftAP until [probe] reports it is reachable.
  ///
  /// Never throws. Returns false on cancellation, timeout, a probe error or
  /// once the service leaves the waiting phase for a transfer. Every probe
  /// and interval wait is bounded and cancelled before returning.
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = softApProbeInterval,
    Duration timeout = softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async {
    final runEpoch = _cancelEpoch;
    final token = _activeSessionToken;
    final signal = _cancelSignal;
    final probeFn = probe ?? isOnSoftApNetwork;
    final deadline = DateTime.now().add(timeout);
    try {
      while (true) {
        if (_sessionEnded(runEpoch, token)) return false;
        if (_softApWaitPhaseEnded) return false;
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) return false;
        final probeCap = remaining < interval ? remaining : interval;
        final outcome = await _waitCancelable<bool>(
          work: () => probeFn(endpoint),
          cap: probeCap,
          signal: signal,
          runEpoch: runEpoch,
          listenerZone: _probeListenerZone(),
        );
        if (_sessionEnded(runEpoch, token)) return false;
        if (outcome.kind == _WaitKind.cancelled) return false;
        if (_softApWaitPhaseEnded) return false;
        if (outcome.kind == _WaitKind.value && outcome.value == true) {
          return true;
        }
        if (outcome.kind == _WaitKind.error) {
          _log('SoftAP probe failed: ${outcome.error.runtimeType}');
        }
        final remainingAfter = deadline.difference(DateTime.now());
        if (remainingAfter <= Duration.zero) return false;
        if (_sessionEnded(runEpoch, token)) return false;
        final waitFor = remainingAfter < interval ? remainingAfter : interval;
        final elapsed = await _waitInterval(waitFor, signal);
        if (!elapsed) return false;
        if (_sessionEnded(runEpoch, token)) return false;
      }
    } catch (e) {
      _log('SoftAP probe wait failed: ${e.runtimeType}');
      return false;
    }
  }

  Future<void> cancel() async {
    final token = _activeSessionToken;
    _cancelled = true;
    // Monotonic and never reset by openSoftAp: an in-flight transfer that is
    // still unwinding must see this cancel and must not publish its `.part`,
    // even if the next session already cleared [_cancelled].
    _cancelEpoch++;
    // Stop appending late slices immediately. The transfer coroutine still
    // closes its own sink and removes only its own `.part`.
    _acceptingSlices = false;
    _openSoftApTransferToken = null;
    if (!_cancelSignal.isCompleted) _cancelSignal.complete();
    if (!(_wifiConfigCompleter?.isCompleted ?? true)) {
      _wifiConfigCompleter!.completeError(StateError('cancelled'));
    }
    if (!(_fileDone?.isCompleted ?? true)) {
      _fileDone!.complete();
    }
    if (_isLatestSession(token)) {
      _emit(_progress.copyWith(phase: ExportPhase.idle, message: '已取消导出'));
    }
    // UI cancellation must not wait for a pending TLS handshake, WebSocket
    // close frame, or BLE write after the Wi-Fi handoff dropped GATT.
    unawaited(
      _teardownLink(closeDeviceWifi: true, sessionToken: token).catchError(
        (Object e) {
          _log('cancel cleanup: $e');
        },
      ),
    );
    unawaited(_restoreAutoJoin(sessionToken: token));
  }

  Future<void> closeSoftApOnly() async {
    try {
      await bleWrite(DeviceCommands.closeWifiMode());
    } catch (e) {
      _log('closeWifiMode failed: $e');
    }
  }

  Future<Directory> _exportDir() => AppPaths.ensureExportsDirectory();

  Future<void> _connectWs(
    WifiEndpoint ep, {
    required bool useSsl,
    required int runEpoch,
    required int sessionToken,
    required Completer<void> signal,
  }) async {
    // Match the Soundcore SDK: retry the configured protocol three times, two
    // seconds apart. Port 443 is WSS; falling back to plain WS only adds long
    // waits and predictable connection resets.
    final schemes = [useSsl ? 'wss' : 'ws'];
    Object? lastErr;
    for (final scheme in schemes) {
      for (var attempt = 1; attempt <= 3; attempt++) {
        // Epoch + session token: a newer session may already have cleared
        // [_cancelled] while this coroutine is still retrying.
        _throwIfSessionEnded(runEpoch, sessionToken);
        final url = '$scheme://${ep.ip}:${ep.port}';
        _log('WS connect $url attempt $attempt/3');
        _emitForSession(
          sessionToken,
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
          _linkOwnerToken = sessionToken;
          final socket = connectSdkWebSocket(url, client);
          candidate = IOWebSocketChannel(socket);
          _ws = candidate;
          await Future.any<void>([
            candidate.ready.timeout(webSocketReadyTimeout),
            signal.future,
          ]);
          _throwIfSessionEnded(runEpoch, sessionToken);
          _rxBuffer.clear();
          final channel = candidate;
          _wsSub = channel.stream.listen(
            (data) {
              if (!_isLatestSession(sessionToken) ||
                  !identical(_ws, channel)) {
                return;
              }
              _onWsData(data);
            },
            onError: (Object e) =>
                _handleWsLinkLost(channel, runEpoch, e, sessionToken),
            onDone: () =>
                _handleWsLinkLost(channel, runEpoch, null, sessionToken),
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
          if (_linkOwnerToken == sessionToken &&
              _wsClient == null &&
              _ws == null &&
              _wsSub == null &&
              _udp == null) {
            _linkOwnerToken = null;
          }
          _throwIfSessionEnded(runEpoch, sessionToken);
          if (attempt < 3) {
            await Future.any<void>([
              Future<void>.delayed(webSocketRetryDelay),
              signal.future,
            ]);
            _throwIfSessionEnded(runEpoch, sessionToken);
          }
        }
      }
    }
    throw StateError('WebSocket connect failed: $lastErr');
  }

  /// Starts the UDP keepalive for the transfer that began at [runEpoch].
  ///
  /// Awaiting the bind keeps a teardown from racing it: once the loop starts,
  /// [_teardownLink] always sees the socket/timer it has to release. A bind
  /// that finishes after a cancel or a newer session closes its socket instead
  /// of publishing a timer nobody will cancel.
  Future<void> _startUdpKeepalive(
    String ip,
    int runEpoch, {
    required int sessionToken,
  }) async {
    RawDatagramSocket? socket;
    try {
      final bound = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket = bound;
      if (_sessionEnded(runEpoch, sessionToken)) {
        bound.close();
        return;
      }
      _udp = bound;
      _linkOwnerToken = sessionToken;
      final addr = InternetAddress(ip);
      final payload = utf8.encode('soundcore-keep-alive-unicast');
      void ping() {
        if (!identical(_udp, bound) ||
            _sessionEnded(runEpoch, sessionToken)) {
          return;
        }
        try {
          bound.send(payload, addr, 32003);
        } catch (e) {
          _log('UDP ping fail: $e');
        }
      }

      ping();
      late final Timer timer;
      timer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (!identical(_udp, bound) ||
            _sessionEnded(runEpoch, sessionToken)) {
          timer.cancel();
          return;
        }
        ping();
      });
      _udpTimer = timer;
    } catch (e) {
      try {
        socket?.close();
      } catch (_) {}
      _log('UDP keepalive unavailable: $e');
    }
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

  /// The live WebSocket closed or errored while the transfer was still running.
  ///
  /// [_teardownLink] nulls [_ws] before cancelling the subscription, so a
  /// callback that still sees its own channel as the live one is an unexpected
  /// close. A cancel is unwound by its own path and must never be reported as
  /// a link loss.
  void _handleWsLinkLost(
    WebSocketChannel channel,
    int runEpoch,
    Object? cause,
    int sessionToken,
  ) {
    if (!identical(_ws, channel)) return;
    if (_sessionEnded(runEpoch, sessionToken)) return;
    _linkLostError ??= WifiExportFailure(wifiLinkLostMessage, cause);
    _log('WS link lost: ${cause ?? 'closed'}');
    // Wake a head or completion wait. Whether the file is failed or still
    // published is decided by [_throwIfLinkLostIncomplete] and the normal
    // completeness checks: bytes already fully received are kept.
    final done = _fileDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Whether the current file's announced bytes were all accepted in order,
  /// i.e. the publish path may still commit it after the link died.
  bool get _bytesComplete {
    final requiredBytes = _expectedSize;
    if (requiredBytes <= 0) return false;
    final expectedFrames =
        requiredBytes ~/ OfflineFileEntry.payloadBytesPerFrame;
    return expectedFrames > 0 &&
        _sliceBytes == requiredBytes &&
        _lastSeq == expectedFrames - 1;
  }

  /// Fail with the recorded link loss unless this file's bytes are complete:
  /// a device close right after the last slice (even before 1A/0A) must still
  /// commit the file through the normal publish path.
  void _throwIfLinkLostIncomplete() {
    final failure = _linkLostError;
    if (failure == null || _bytesComplete) return;
    throw failure;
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

      try {
        _fileSink?.add(out);
      } catch (error) {
        // A sink whose underlying stream already failed can reject `add`
        // synchronously; that is the same disk/write failure as the async
        // one, so fail the transfer instead of letting it escape the packet
        // handler.
        _failTransfer(WifiExportFailure(wifiExportGenericText, error));
        return;
      }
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
    int runEpoch, {
    required int sessionToken,
  }) async {
    _throwIfSessionEnded(runEpoch, sessionToken);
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
    //
    // Probe the `.part` synchronously first: `openWrite` starts its open
    // asynchronously and reports a failure only through the sink, so an
    // unopenable path (e.g. a directory squatting on `.part`) would surface as
    // an uncaught zone error. Opening it here fails the attempt where it can
    // still be handled.
    try {
      partFile.openSync(mode: FileMode.writeOnly).closeSync();
    } catch (error) {
      throw WifiExportFailure(wifiExportGenericText, error);
    }
    final attemptSink = partFile.openWrite();
    // The sink can still fail later (disk full, permission lost). `done` is
    // the only future that reports it, and `flush()` may then wait forever on
    // the broken stream — capture the failure and stop waiting for it.
    Object? sinkFailure;
    final sinkFinished = attemptSink.done.then<void>(
      (_) {},
      onError: (Object error) {
        sinkFailure = error;
      },
    );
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
      _throwIfSessionEnded(runEpoch, sessionToken);

      // A close while the head is still outstanding must fail now instead of
      // running out the 20 s head timeout and then the per-file deadline.
      _throwIfLinkLostIncomplete();

      // Wait for completion: either 1A0A or the exact announced byte count.
      // `_expectedSize` is the grow-only max, so this waits for the same value
      // the completion check below uses.
      final deadline = DateTime.now().add(
        Duration(seconds: 30 + (_expectedSize ~/ 8000).clamp(10, 600)),
      );
      while (!_sessionEnded(runEpoch, sessionToken) &&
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
      _throwIfSessionEnded(runEpoch, sessionToken);
      _throwIfMismatchedHead(file.fileId);
      final fatal = _fatalError;
      if (fatal != null) throw fatal;
      // The link died while this file was still incomplete: fail with the
      // link-loss copy instead of the raw byte-count error, and do it here
      // rather than waiting for the deadline (the wake completed `_fileDone`).
      _throwIfLinkLostIncomplete();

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
      _throwIfSessionEnded(runEpoch, sessionToken);
      // Do not wait on a sink that already failed: a broken stream can leave
      // `flush()` pending forever. `sinkFinished` completes on the failure and
      // the check below turns it into a normal export failure.
      await Future.any<void>([attemptSink.flush(), sinkFinished]);
      final writeFailure = sinkFailure;
      if (writeFailure != null) {
        throw WifiExportFailure(wifiExportGenericText, writeFailure);
      }
      await attemptSink.close();
      if (identical(_fileSink, attemptSink)) _fileSink = null;

      // Verify what actually reached disk before publishing it.
      _throwIfSessionEnded(runEpoch, sessionToken);
      final length = await partFile.length();
      if (length != requiredBytes) {
        throw StateError(
          '未接收完整文件 ${file.fileId}（$length/$requiredBytes 字节），'
          '已放弃本次导出。',
        );
      }
      // Record the commit before publishing so an interrupted run never
      // loses track of what reached disk. A journal failure fails closed:
      // the `.part` is removed by the catch below and the rename never runs.
      await _recordCommit(
        attemptToken,
        file.fileId,
        length,
        file.payloadBytes,
        sessionToken: sessionToken,
      );
      // Last cancel check before the commit point. Once `rename` starts the
      // export is committed and is never rolled back or deleted.
      _throwIfSessionEnded(runEpoch, sessionToken);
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
        // A broken sink may never finish closing; the failure future already
        // completed, so stop waiting for it as soon as it has.
        await Future.any<void>([attemptSink.close(), sinkFinished]);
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

  Future<void> _teardownLink({
    required bool closeDeviceWifi,
    int? sessionToken,
  }) async {
    final token = sessionToken ?? _activeSessionToken;
    Timer? ownedUdpTimer;
    RawDatagramSocket? ownedUdp;
    StreamSubscription? ownedWsSub;
    WebSocketChannel? ownedWs;
    HttpClient? ownedWsClient;
    if (_linkOwnerToken == token) {
      ownedUdpTimer = _udpTimer;
      _udpTimer = null;
      ownedUdp = _udp;
      _udp = null;
      ownedWsSub = _wsSub;
      _wsSub = null;
      ownedWs = _ws;
      _ws = null;
      ownedWsClient = _wsClient;
      _wsClient = null;
      _linkOwnerToken = null;
    }
    StreamSubscription<DecodedPacket>? ownedBleSub;
    if (_bleSubOwnerToken == token) {
      ownedBleSub = _bleSub;
      _bleSub = null;
      _bleSubOwnerToken = null;
    }
    var issueClose = false;
    if (closeDeviceWifi &&
        token == _activeSessionToken &&
        _deviceWifiCloseIssuedFor != token) {
      _deviceWifiCloseIssuedFor = token;
      issueClose = true;
    }

    ownedUdpTimer?.cancel();
    try {
      ownedUdp?.close();
    } catch (_) {}
    // Force-closing the client interrupts a pending DNS/TCP/TLS handshake.
    ownedWsClient?.close(force: true);
    try {
      await ownedWsSub?.cancel().timeout(const Duration(seconds: 1));
    } catch (_) {}
    try {
      await ownedWs?.sink.close().timeout(const Duration(seconds: 1));
    } catch (_) {}

    if (issueClose) {
      try {
        // No outer timeout: the deadline belongs to the single writer
        // (wire arbiter / `_writeStreaming`) so a timed-out frame is removed
        // from its queue instead of being written later by a racing future.
        await bleWrite(DeviceCommands.closeWifiMode());
      } catch (e) {
        _log('closeWifiMode: $e');
      }
    }

    try {
      await ownedBleSub?.cancel();
    } catch (e) {
      _log('bleSub cancel failed: ${e.runtimeType}');
    }
  }

  Future<int?> _lengthOrNull(String path) async {
    try {
      return await File(path).length();
    } catch (_) {
      return null;
    }
  }

  Future<T> _serializeJournal<T>(Future<T> Function() op) {
    final previous = _journalTail;
    final done = Completer<void>();
    _journalTail = done.future;
    return () async {
      await previous;
      try {
        return await op();
      } finally {
        if (!done.isCompleted) done.complete();
      }
    }();
  }

  Future<WifiExportPlan?> _loadJournal() => _serializeJournal(_loadJournalRaw);

  Future<WifiExportPlan?> _loadJournalRaw() async {
    try {
      return await journal.load().timeout(_journalIoTimeout);
    } catch (e) {
      _log('Journal load failed: ${e.runtimeType}');
      rethrow;
    }
  }

  Future<void> _writeJournalRaw(WifiExportPlan plan) async {
    try {
      await journal.write(plan).timeout(_journalIoTimeout);
    } catch (e) {
      _log('Journal write failed: ${e.runtimeType}');
      rethrow;
    }
  }

  Future<void> _clearJournalRawQuiet() async {
    try {
      await journal.clear().timeout(_journalIoTimeout);
    } catch (e) {
      _log('Journal clear failed: ${e.runtimeType}');
    }
  }

  Future<void> _clearJournalQuiet({int? sessionToken, int? runEpoch}) {
    return _serializeJournal(() async {
      if (sessionToken != null && !_isLatestSession(sessionToken)) return;
      if (runEpoch != null && _cancelEpoch != runEpoch) return;
      await _clearJournalRawQuiet();
    });
  }

  Future<WifiExportPlan> _seedPlan(
    List<OfflineFileEntry> files,
    Directory outDir, {
    required int sessionToken,
  }) async {
    final seenIds = <int>{};
    for (final file in files) {
      if (!seenIds.add(file.fileId)) {
        throw WifiExportFailure(
          wifiExportGenericText,
          StateError('Duplicate manifest file id'),
        );
      }
    }
    return _serializeJournal(() async {
      if (!_isLatestSession(sessionToken)) {
        throw StateError('已取消 Wi-Fi 导出');
      }
      final epoch = ++_planEpoch;
      _discardedEpoch = null;
      try {
        final previous = _plan ?? await _loadJournalRaw();
        final oldItems = <int, WifiExportPlanItem>{};
        if (previous != null && p.equals(previous.targetDir, outDir.path)) {
          for (final item in previous.items) {
            oldItems[item.fileId] = item;
          }
        }
        final items = <WifiExportPlanItem>[];
        for (final file in files) {
          final payloadBytes = file.payloadBytes;
          if (payloadBytes <= 0 ||
              payloadBytes % OfflineFileEntry.payloadBytesPerFrame != 0) {
            _log('Skipping ${file.fileId}: invalid payload size $payloadBytes');
            continue;
          }
          final oldCommitted = oldItems[file.fileId]?.committedBytes;
          int? committed;
          if (oldCommitted != null && oldCommitted == payloadBytes) {
            final onDisk = await _lengthOrNull(
              p.join(outDir.path, '${file.fileId}.opus'),
            );
            if (onDisk == oldCommitted) committed = oldCommitted;
          }
          items.add(
            WifiExportPlanItem(
              fileId: file.fileId,
              payloadBytes: payloadBytes,
              committedBytes: committed,
            ),
          );
        }
        final plan = WifiExportPlan(targetDir: outDir.path, items: items);
        await _writeJournalRaw(plan);
        if (epoch == _planEpoch) {
          if (_isLatestSession(sessionToken)) {
            _plan = plan;
          }
        } else if (_discardedEpoch == _planEpoch && _plan == null) {
          // A discard landed while the seed write was in flight; remove the
          // journal that stale write may have recreated.
          await _clearJournalRawQuiet();
        }
        return plan;
      } on WifiExportFailure {
        rethrow;
      } catch (e) {
        throw WifiExportFailure(wifiExportGenericText, e);
      }
    });
  }

  Future<void> _recordCommit(
    int attemptToken,
    int fileId,
    int bytes,
    int payloadBytes, {
    required int sessionToken,
  }) async {
    final plan = _plan;
    if (plan == null || !_ownsAttempt(attemptToken)) return;
    final epoch = _planEpoch;
    if (bytes != payloadBytes) {
      _log('Commit length mismatch for $fileId: $bytes/$payloadBytes');
    }
    await _serializeJournal(() async {
      if (!_isLatestSession(sessionToken) ||
          !_ownsAttempt(attemptToken) ||
          epoch != _planEpoch ||
          _plan == null) {
        return;
      }
      final currentPlan = _plan!;
      final next = currentPlan.withCommitted(fileId, bytes);
      try {
        await _writeJournalRaw(next);
      } catch (e) {
        throw WifiExportFailure(wifiExportGenericText, e);
      }
      if (epoch != _planEpoch) {
        // A discard landed while this commit write was in flight: never
        // restore the discarded plan, and remove the journal the stale write
        // recreated when the discard is still the latest plan boundary.
        if (_discardedEpoch == _planEpoch && _plan == null) {
          await _clearJournalRawQuiet();
        }
        return;
      }
      if (_ownsAttempt(attemptToken) && _isLatestSession(sessionToken)) {
        _plan = next;
      }
    });
  }

  Future<String> _autoJoinSoftAp(
    String ssid,
    String password,
    int runEpoch,
    int sessionToken,
  ) async {
    final manual = '设备热点已就绪，请加入「$ssid」';
    final signal = _cancelSignal;

    void throwIfCancelled() {
      if (_sessionEnded(runEpoch, sessionToken)) {
        throw StateError('已取消 Wi-Fi 导出');
      }
    }

    if (_autoJoinActive) {
      final restoreOutcome = await _waitCancelable<bool>(
        work: () async {
          await _restoreAutoJoin(sessionToken: sessionToken);
          return true;
        },
        cap: autoJoinRestoreTimeout,
        signal: signal,
        runEpoch: runEpoch,
      );
      if (restoreOutcome.kind == _WaitKind.cancelled ||
          _sessionEnded(runEpoch, sessionToken)) {
        throw StateError('已取消 Wi-Fi 导出');
      }
    }
    throwIfCancelled();
    final joiner = autoJoiner;
    if (joiner == null || !autoJoinHotspot) {
      throwIfCancelled();
      return manual;
    }

    final capability = await _waitCancelable<bool>(
      work: () => joiner.canAutoJoin,
      cap: autoJoinCapabilityTimeout,
      signal: signal,
      runEpoch: runEpoch,
    );
    if (capability.kind == _WaitKind.cancelled ||
        _sessionEnded(runEpoch, sessionToken)) {
      throw StateError('已取消 Wi-Fi 导出');
    }
    if (capability.kind == _WaitKind.error) {
      _log(
        'Wi-Fi auto-join capability failed: '
        '${capability.error.runtimeType}',
      );
    }
    if (capability.kind != _WaitKind.value || capability.value != true) {
      throwIfCancelled();
      return manual;
    }

    throwIfCancelled();
    _autoJoinActive = true;
    _autoJoinOwnerToken = sessionToken;
    final attempt = ++_autoJoinAttempt;
    throwIfCancelled();
    _emitForSession(
      sessionToken,
      _progress.copyWith(message: '正在自动连接设备热点「$ssid」…'),
    );

    Future<WifiAutoJoinStatus> joinFuture;
    try {
      joinFuture = joiner.joinHidden(ssid: ssid, password: password);
    } catch (e) {
      _log('Wi-Fi auto-join rejected synchronously: ${e.runtimeType}');
      if (_autoJoinOwnerToken == sessionToken) {
        _autoJoinActive = false;
        _autoJoinOwnerToken = null;
      }
      throwIfCancelled();
      return '未能自动连接设备热点，请手动加入「$ssid」';
    }

    var joinSettled = false;
    WifiAutoJoinStatus? joinStatus;
    var lateRestoreStarted = false;
    var gaveUp = false;
    final outcomeCompleter = Completer<_JoinOutcome>();

    void finishOutcome(_JoinOutcome outcome) {
      if (!outcomeCompleter.isCompleted) outcomeCompleter.complete(outcome);
    }

    void restoreLateIfNeeded() {
      if (!_isLatestSession(sessionToken)) return;
      if (!lateRestoreStarted &&
          attempt == _autoJoinAttempt &&
          joinSettled &&
          joinStatus == WifiAutoJoinStatus.joined) {
        lateRestoreStarted = true;
        unawaited(_restorePreviousNow('late join'));
      }
    }

    unawaited(
      joinFuture.then<void>(
        (status) {
          joinSettled = true;
          joinStatus = status;
          if (status == WifiAutoJoinStatus.joined &&
              gaveUp &&
              !lateRestoreStarted) {
            restoreLateIfNeeded();
          }
          finishOutcome(_JoinOutcome.status(status));
        },
        onError: (Object error, StackTrace stack) {
          _log('Wi-Fi auto-join failed: ${error.runtimeType}');
          joinSettled = true;
          joinStatus = WifiAutoJoinStatus.failed;
          finishOutcome(const _JoinOutcome.failed());
        },
      ),
    );
    unawaited(
      signal.future.then<void>(
        (_) => finishOutcome(const _JoinOutcome.cancelled()),
        onError: (Object _) => finishOutcome(const _JoinOutcome.cancelled()),
      ),
    );
    final timer = Timer(autoJoinTimeout, () {
      finishOutcome(const _JoinOutcome.timeout());
    });

    _JoinOutcome outcome;
    try {
      outcome = await outcomeCompleter.future;
    } finally {
      timer.cancel();
    }

    if (outcome.cancelled || _sessionEnded(runEpoch, sessionToken)) {
      gaveUp = true;
      restoreLateIfNeeded();
      throw StateError('已取消 Wi-Fi 导出');
    }
    if (outcome.timedOut) {
      gaveUp = true;
      restoreLateIfNeeded();
      throwIfCancelled();
      return '未能自动连接设备热点，请手动加入「$ssid」';
    }
    if (outcome.failed) {
      gaveUp = true;
      restoreLateIfNeeded();
      throwIfCancelled();
      _log('Wi-Fi auto-join status: ${WifiAutoJoinStatus.failed.name}');
      return '未能自动连接设备热点，请手动加入「$ssid」';
    }
    final status = outcome.status!;
    if (status != WifiAutoJoinStatus.joined) {
      gaveUp = true;
      restoreLateIfNeeded();
      throwIfCancelled();
      _log('Wi-Fi auto-join status: ${status.name}');
      return '未能自动连接设备热点，请手动加入「$ssid」';
    }
    throwIfCancelled();
    _log('Wi-Fi auto-join status: ${status.name}');
    return '已连接设备热点「$ssid」';
  }

  Future<_WaitOutcome<T>> _waitCancelable<T>({
    required Future<T> Function() work,
    required Duration cap,
    required Completer<void> signal,
    required int runEpoch,
    Zone? listenerZone,
  }) {
    final completer = Completer<_WaitOutcome<T>>();
    var done = false;
    Timer? timer;
    void finish(_WaitOutcome<T> outcome) {
      if (done) return;
      done = true;
      timer?.cancel();
      timer = null;
      if (!completer.isCompleted) completer.complete(outcome);
    }

    unawaited(
      signal.future.then<void>(
        (_) => finish(_WaitOutcome<T>.cancelled()),
        onError: (Object _) => finish(_WaitOutcome<T>.cancelled()),
      ),
    );
    if (_cancelledSince(runEpoch)) {
      finish(_WaitOutcome<T>.cancelled());
      return completer.future;
    }
    timer = Timer(cap, () => finish(_WaitOutcome<T>.timeout()));
    Future<T> future;
    try {
      future = work();
    } catch (error) {
      finish(_WaitOutcome<T>.error(error));
      return completer.future;
    }
    void attach() {
      unawaited(
        future.then<void>(
          (value) => finish(_WaitOutcome<T>.value(value)),
          onError: (Object error, StackTrace stack) =>
              finish(_WaitOutcome<T>.error(error)),
        ),
      );
    }

    final zone = listenerZone;
    if (zone == null) {
      attach();
    } else {
      zone.run(attach);
    }
    return completer.future;
  }

  /// Error zone for listening to a caller-supplied probe future.
  ///
  /// A guarded child zone has a different error zone from futures created by
  /// its caller; errors cannot cross that boundary and would be reported as
  /// uncaught in the caller's zone instead of reaching our handler. When the
  /// current zone is itself an error zone, listen from its parent so a probe
  /// future passed in from the surrounding code stays in the same error zone.
  Zone _probeListenerZone() {
    final current = Zone.current;
    if (current.errorZone != current) return current;
    return current.parent ?? current;
  }

  Future<bool> _waitInterval(Duration duration, Completer<void> signal) {
    final completer = Completer<bool>();
    var done = false;
    Timer? timer;
    void finish(bool elapsed) {
      if (done) return;
      done = true;
      timer?.cancel();
      timer = null;
      if (!completer.isCompleted) completer.complete(elapsed);
    }

    unawaited(
      signal.future.then<void>(
        (_) => finish(false),
        onError: (Object _) => finish(false),
      ),
    );
    timer = Timer(duration, () => finish(true));
    return completer.future;
  }

  Future<void> _restoreAutoJoin({int? sessionToken}) async {
    if (sessionToken != null && !_isLatestSession(sessionToken)) return;
    if (!_autoJoinActive) return;
    _autoJoinActive = false;
    _autoJoinOwnerToken = null;
    await _restorePreviousNow('teardown');
  }

  Future<void> _restorePreviousNow(String reason) async {
    final joiner = autoJoiner;
    if (joiner == null) return;
    try {
      await joiner.restorePrevious().timeout(autoJoinRestoreTimeout);
    } catch (e) {
      _log(
        'Wi-Fi restore previous network failed ($reason): '
        '${e.runtimeType}',
      );
    }
  }

  Future<void> dispose() async {
    await cancel();
    await _progressController.close();
  }
}

enum _WaitKind { value, error, timeout, cancelled }

class _WaitOutcome<T> {
  const _WaitOutcome.value(this.value) : kind = _WaitKind.value, error = null;

  const _WaitOutcome.error(this.error) : kind = _WaitKind.error, value = null;

  const _WaitOutcome.timeout()
    : kind = _WaitKind.timeout,
      value = null,
      error = null;

  const _WaitOutcome.cancelled()
    : kind = _WaitKind.cancelled,
      value = null,
      error = null;

  final _WaitKind kind;
  final T? value;
  final Object? error;
}

class _JoinOutcome {
  const _JoinOutcome.status(this.status)
    : cancelled = false,
      timedOut = false,
      failed = false;

  const _JoinOutcome.cancelled()
    : status = null,
      cancelled = true,
      timedOut = false,
      failed = false;

  const _JoinOutcome.timeout()
    : status = null,
      cancelled = false,
      timedOut = true,
      failed = false;

  const _JoinOutcome.failed()
    : status = null,
      cancelled = false,
      timedOut = false,
      failed = true;

  final WifiAutoJoinStatus? status;
  final bool cancelled;
  final bool timedOut;
  final bool failed;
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
