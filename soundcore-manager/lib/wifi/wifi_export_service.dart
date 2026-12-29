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
import '../l10n/app_l10n.dart';
import '../platform/app_paths.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import '../state/export_provenance.dart';
import '../state/local_export_publish.dart';
import 'wifi_auto_join.dart';
import 'wifi_export_digest.dart';
import 'wifi_export_error.dart';
import 'wifi_export_journal.dart';

part 'wifi_export_service/models.dart';
part 'wifi_export_service/session_lifecycle.dart';
part 'wifi_export_service/ws_transport.dart';
part 'wifi_export_service/journal_plan.dart';
part 'wifi_export_service/auto_join.dart';

/// Callback run after a transfer's raw completion and before the hotspot is
/// torn down, with the paths committed by this run.
typedef BeforeTeardownHook = Future<void> Function(List<String> committedPaths);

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
    this.beforeTeardownTimeout = defaultBeforeTeardownTimeout,
    WifiExportJournalStore? journal,
    this.publisher,
    this.autoJoiner,
    this.autoJoinHotspot = false,
    // Above the native joinHidden total deadline (20 s); a native call that
    // returns around its deadline is still observed by the orchestrator.
    this.autoJoinTimeout = const Duration(seconds: 25),
    this.autoJoinCapabilityTimeout = const Duration(seconds: 3),
    this.autoJoinRestoreTimeout = const Duration(seconds: 45),
    this.autoJoinLeaveTimeout = const Duration(seconds: 30),
    this.bleReconnectBudget = const Duration(seconds: 8),
    this.bleCloseRetryInterval = const Duration(seconds: 5),
    this.bleCloseRetryWindow = const Duration(seconds: 60),
    this.reconnectBleForClose,
    this.onHotspotAttentionChanged,
  }) : crypto = crypto ?? DeviceCrypto(),
       journal = journal ?? WifiExportJournalStore();

  final Stream<DecodedPacket> blePackets;
  final Future<void> Function(List<int> frame) bleWrite;
  final DeviceCrypto crypto;
  final WifiExportJournalStore journal;

  /// Shared atomic publish entry for the final rename and its provenance
  /// record; null falls back to a lazy per-instance in-memory default.
  final LocalExportPublisher? publisher;

  LocalExportPublisher? _lazyPublisher;

  /// The injected publisher, or an in-memory default that never persists
  /// provenance. Created on first use so a service without provenance pays
  /// nothing for it.
  LocalExportPublisher get _effectivePublisher =>
      publisher ??
      (_lazyPublisher ??= LocalExportPublisher(
        index: ExportProvenanceIndex(enabled: false),
      ));

  /// Device the journal batch is bound to, or null while no device is known.
  ///
  /// Set by the controller before every journal operation. Plans written
  /// while set carry it; recovery only resumes a plan bound to the same
  /// device, and a legacy unbound journal is not trusted once a device is
  /// known.
  String? deviceId;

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

  /// Upper bound for waiting on [WifiAutoJoiner.leave].
  final Duration autoJoinLeaveTimeout;

  /// Budget for reconnecting BLE before sending `closeWifiMode` (L step 2).
  final Duration bleReconnectBudget;

  /// Background BLE hotspot-close retry interval / window after attention.
  final Duration bleCloseRetryInterval;
  final Duration bleCloseRetryWindow;

  /// Optional controller callback that tries to bring BLE back before L step
  /// 2. When null the service writes with the existing [bleWrite] seam.
  final Future<bool> Function()? reconnectBleForClose;

  /// Optional narrow signal reporting whether the network cleanup left the Mac
  /// in the attention state. Lets the controller surface the home/menu-bar
  /// alarm even when the progress phase is not `done` (cancel/error/startup).
  final void Function(bool attention)? onHotspotAttentionChanged;

  /// How long to wait for the device's 1A/0A after a file's byte count is
  /// complete. The device can send it late; if the next file's request goes
  /// out first, that stale done would complete the next file's completer
  /// before any of its data arrives. Tests shorten this.
  final Duration fileDoneGrace;

  /// Upper bound for waiting on the [beforeTeardown] hook.
  final Duration beforeTeardownTimeout;

  /// Soundcore SDK default `wifiConnectionDelayMS` for D3200 SoftAP startup.
  static const softApStartupDelay = Duration(seconds: 10);
  static const webSocketReadyTimeout = Duration(seconds: 6);
  static const webSocketRetryDelay = Duration(milliseconds: 500);
  static const Duration softApProbeInterval = Duration(milliseconds: 1500);
  static const Duration softApProbeTimeout = Duration(minutes: 2);
  static const Duration defaultBeforeTeardownTimeout = Duration(seconds: 30);
  static const Duration _journalIoTimeout = Duration(seconds: 2);

  /// Detect the device subnet without opening its single embedded WSS listener.
  /// The Soundcore SDK checks the joined Wi-Fi network before connecting; a raw
  /// TCP probe can occupy port 443 while the device waits for a TLS handshake.
  static Future<bool> isOnSoftApNetwork(WifiEndpoint ep) async {
    // Let failures propagate so callers using `_probeOrNull` see `null`
    // (unknown) instead of a false "not on hotspot" proof.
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
  /// Both [_seedPlan] and [discardPendingBatch] advance it; [_recordWritten]
  /// and [_recordPublished] capture it before writing the journal so an older
  /// write that completes after a discard cannot resurrect `_plan`.
  int _planEpoch = 0;

  /// Generation whose journal [discardPendingBatch] cleared successfully, or
  /// null when the latest plan boundary was not a completed discard.
  int? _discardedEpoch;
  bool _autoJoinActive = false;
  int _autoJoinAttempt = 0;

  /// True once [WifiAutoJoiner.prepareSession] snapped the previous network
  /// and wrote the hotspot session journal for the current export.
  bool _hotspotSessionPrepared = false;
  bool _preparedAdminRequired = false;
  int? _hotspotCleanupToken;
  Future<void>? _hotspotCleanupFuture;
  int? _hotspotCleanupFutureToken;
  Timer? _bleCloseRetryTimer;
  int _bleCloseRetryGeneration = 0;
  WifiLeaveResult? _lastLeaveOutcome;
  WifiRestoreResult? _lastRestoreOutcome;
  bool _disposed = false;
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
    if (_disposed) return;
    _progress = p;
    if (!_progressController.isClosed) _progressController.add(p);
  }

  void _reportAttention(bool attention) {
    if (_disposed) return;
    onHotspotAttentionChanged?.call(attention);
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
      throw WifiExportStateError(
        WifiExportErrorKind.cancelled,
        AppL10n.current.wifiErrorExportCancelled,
      );
    }
  }

  void _log(String m) => debugPrint('[WiFiExport] $m');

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
        phase == ExportPhase.leaving ||
        phase == ExportPhase.done ||
        phase == ExportPhase.error;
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
        message: AppL10n.current.wifiProgressOpeningSoftAp,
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
            WifiExportStateError(
              WifiExportErrorKind.rejected,
              AppL10n.current.wifiErrorRejected,
            ),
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
            throw WifiExportStateError(
              WifiExportErrorKind.cancelled,
              AppL10n.current.wifiErrorExportCancelled,
            );
          }
          // A newer session woke this stale 1A05 wait early. Keep the same
          // timeout classification the caller would have seen on timeout, but
          // never publish an error over the newer session.
          throw WifiExportFailure(
            softApTimeoutMessage,
            configFailure ??
                WifiExportStateError(
                  WifiExportErrorKind.cancelled,
                  AppL10n.current.wifiErrorExportCancelled,
                ),
          );
        }
        if (ep == null) {
          throw configFailure ??
              WifiExportStateError(
                WifiExportErrorKind.noConfig,
                AppL10n.current.wifiErrorNoConfig,
              );
        }
        _emitForSession(
          token,
          _progress.copyWith(
            phase: ExportPhase.awaitJoin,
            message: AppL10n.current.wifiProgressStartingHotspot,
            endpoint: ep,
            ssid: s,
            password: pw,
            autoJoinStage: WifiAutoJoinStage.starting,
            verifyingIntegrity: false,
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
        await _prepareHotspotSession(
          ssid: s,
          deviceIp: ep.ip,
          runEpoch: runEpoch,
          sessionToken: token,
          signal: signal,
        );
        _throwIfSessionEnded(runEpoch, token);
        if (!_autoJoinActive && (autoJoiner == null || !autoJoinHotspot)) {
          _emitForSession(
            token,
            _progress.copyWith(
              message: AppL10n.current.wifiProgressJoinHotspot(s),
              clearAutoJoinStage: true,
              verifyingIntegrity: false,
            ),
          );
          succeeded = true;
          return ep;
        }
        final ({String message, WifiAutoJoinStage? autoJoinStage}) autoJoin;
        try {
          autoJoin = await _autoJoinSoftAp(s, pw, runEpoch, token);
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
        _emitForSession(
          token,
          _progress.copyWith(
            message: autoJoin.message,
            autoJoinStage: autoJoin.autoJoinStage,
            clearAutoJoinStage: autoJoin.autoJoinStage == null,
            verifyingIntegrity: false,
          ),
        );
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
            message: AppL10n.current.wifiProgressHotspotTimeout,
            clearAutoJoinStage: true,
            verifyingIntegrity: false,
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
    BeforeTeardownHook? beforeTeardown,
  }) async {
    if (files.isEmpty) return const [];
    if (_cancelled) {
      throw WifiExportStateError(
        WifiExportErrorKind.cancelled,
        AppL10n.current.wifiErrorExportCancelled,
      );
    }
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
      beforeTeardown: beforeTeardown,
    );
  }

  Future<List<String>> _transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    required bool useSsl,
    required int sessionToken,
    BeforeTeardownHook? beforeTeardown,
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
        message: AppL10n.current.wifiProgressConnectingWs(
          endpoint.displayEndpoint,
        ),
        endpoint: endpoint,
        totalFiles: files.length,
        currentFileIndex: 0,
        clearError: true,
        clearAutoJoinStage: true,
        verifyingIntegrity: false,
      ),
    );

    try {
      final outDir = await _exportDir();
      if (_sessionEnded(runEpoch, sessionToken)) return saved;
      final plan = await _seedPlan(
        files,
        outDir,
        sessionToken: sessionToken,
        deviceId: deviceId,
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
            message: paths.isEmpty
                ? AppL10n.current.wifiProgressNoFilesSaved
                : AppL10n.current.wifiProgressExportedCount(paths.length),
            currentFileIndex: files.length,
            totalFiles: files.length,
            savedPaths: List.unmodifiable(paths),
            clearError: true,
            clearAutoJoinStage: true,
            verifyingIntegrity: false,
          ),
        );
        await _runBeforeTeardown(
          beforeTeardown,
          List<String>.unmodifiable(paths),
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
              message: AppL10n.current.wifiProgressSavedFile(p.basename(path)),
              currentFileId: item.fileId,
              currentFileIndex: i + 1,
              totalFiles: files.length,
              bytesReceived: item.payloadBytes,
              bytesExpected: item.payloadBytes,
              savedPaths: List.unmodifiable(saved),
              clearAutoJoinStage: true,
              verifyingIntegrity: false,
            ),
          );
          continue;
        }
        _emitForSession(
          sessionToken,
          _progress.copyWith(
            phase: ExportPhase.transferring,
            message: AppL10n.current.wifiProgressTransferring(f.title),
            currentFileId: f.fileId,
            currentFileIndex: i,
            totalFiles: files.length,
            bytesReceived: 0,
            bytesExpected: f.payloadBytes,
            clearAutoJoinStage: true,
            verifyingIntegrity: false,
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
              message: AppL10n.current.wifiProgressSavedFile(p.basename(path)),
              currentFileIndex: i + 1,
              bytesReceived: f.payloadBytes,
              clearAutoJoinStage: true,
              verifyingIntegrity: false,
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
          message: saved.isEmpty
              ? AppL10n.current.wifiProgressNoFilesSaved
              : AppL10n.current.wifiProgressExportedCount(saved.length),
          currentFileIndex: files.length,
          savedPaths: List.unmodifiable(saved),
          clearAutoJoinStage: true,
          verifyingIntegrity: false,
        ),
      );
      await _runBeforeTeardown(
        beforeTeardown,
        List<String>.unmodifiable(saved),
      );
      return saved;
    } catch (e) {
      if (_sessionEnded(runEpoch, sessionToken)) {
        if (_isLatestSession(sessionToken) && _cancelledSince(runEpoch)) {
          _emit(
            _progress.copyWith(
              phase: ExportPhase.idle,
              message: AppL10n.current.statusExportCancelled,
              clearError: true,
              clearAutoJoinStage: true,
              verifyingIntegrity: false,
            ),
          );
        }
        return saved;
      }
      _emitForSession(
        sessionToken,
        _progress.copyWith(
          phase: ExportPhase.error,
          message: AppL10n.current.statusExportFailed,
          // The raw exception (with its WebSocket/Socket details) stays in
          // `_log`; the UI only receives safe, actionable copy.
          error: wifiExportErrorText(e),
          savedPaths: List.unmodifiable(saved),
          clearAutoJoinStage: true,
          verifyingIntegrity: false,
        ),
      );
      rethrow;
    } finally {
      await _cleanupHotspotForSession(
        sessionToken: sessionToken,
        endpoint: endpoint,
        runEpoch: runEpoch,
        reason: 'teardown',
      );
    }
  }

  /// Runs [hook] with the committed paths after a raw `done` emission and
  /// before the hotspot teardown. Failing, throwing or hanging hooks never
  /// block the transfer or change the returned paths; one content-free log
  /// line records only the error type.
  Future<void> _runBeforeTeardown(
    BeforeTeardownHook? hook,
    List<String> committedPaths,
  ) async {
    if (hook == null) return;
    try {
      await hook(committedPaths).timeout(beforeTeardownTimeout);
    } catch (e) {
      _log('beforeTeardown hook failed: ${e.runtimeType}');
    }
  }

  /// Snapshot of a resumable batch that still has remaining work.
  ///
  /// Never throws. A read failure or timeout logs one content-free category
  /// line and returns null without deleting the journal, creating directories
  /// or writing anything. A plan bound to another device is not resumable
  /// here; a legacy unbound plan stays resumable, but its state-less
  /// length-only commits cannot prove which device wrote the file once a
  /// device is known, so they are reported pending. Each item is reconciled
  /// against the target on disk; committed items keep their reconciled state
  /// and every other item is reported as plain pending. A plan whose files
  /// are all complete is cleared and reported as null.
  Future<WifiExportPlan?> pendingBatch() async {
    final token = _activeSessionToken;
    final runEpoch = _cancelEpoch;
    bool stale() => !_isLatestSession(token) || _cancelEpoch != runEpoch;
    try {
      final source = _plan ?? await _loadJournal();
      if (source == null || stale()) return null;
      final currentDevice = deviceId;
      final sourceDevice = source.deviceId;
      if (sourceDevice != null && sourceDevice != currentDevice) {
        return null;
      }
      final legacyUntrusted = sourceDevice == null && currentDevice != null;
      final items = <WifiExportPlanItem>[];
      for (final item in source.items) {
        final reconciled = await reconcileWifiExportItem(
          item,
          source.targetDir,
        );
        if (stale()) return null;
        final trustedCommit = reconciled.isCommitted &&
            !(legacyUntrusted &&
                reconciled.publishState ==
                    WifiExportItemState.legacyPublished);
        items.add(
          trustedCommit
              ? reconciled
              : WifiExportPlanItem(
                  fileId: item.fileId,
                  payloadBytes: item.payloadBytes,
                ),
        );
      }
      final trimmed = WifiExportPlan(
        targetDir: source.targetDir,
        items: items,
        deviceId: sourceDevice,
      );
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
  Future<List<String>> continuePendingBatch({
    BeforeTeardownHook? beforeTeardown,
  }) async {
    final endpoint = _progress.endpoint;
    if (endpoint == null) {
      throw WifiExportFailure(softApTimeoutMessage);
    }
    return continuePendingBatchTo(endpoint, beforeTeardown: beforeTeardown);
  }

  /// Continue the interrupted batch against an explicit [endpoint].
  ///
  /// Returns an empty list without connecting when there is no remaining
  /// plan. Completed files are skipped by [transferFiles].
  Future<List<String>> continuePendingBatchTo(
    WifiEndpoint endpoint, {
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) async {
    final runEpoch = _cancelEpoch;
    final pending = _openSoftApTransferToken;
    final adoptedOpenSoftAp = pending != null && _isLatestSession(pending);
    final token = adoptedOpenSoftAp ? pending : _beginSession();
    var handedOff = false;
    var earlyReason = 'teardown';
    try {
      final plan = await pendingBatch();
      if (plan == null) {
        earlyReason = 'empty_plan';
        return const [];
      }
      try {
        _throwIfSessionEnded(runEpoch, token);
      } catch (_) {
        earlyReason = 'cancel';
        rethrow;
      }
      if (_openSoftApTransferToken == token) {
        _openSoftApTransferToken = null;
      }
      handedOff = true;
      return await _transferFiles(
        endpoint: endpoint,
        files: [for (final item in plan.items) item.entry],
        useSsl: useSsl,
        sessionToken: token,
        beforeTeardown: beforeTeardown,
      );
    } finally {
      if (!handedOff) {
        if (_openSoftApTransferToken == token) {
          _openSoftApTransferToken = null;
        }
        if (adoptedOpenSoftAp || _hotspotSessionPrepared || _autoJoinActive) {
          await _cleanupHotspotForSession(
            sessionToken: token,
            endpoint: endpoint,
            runEpoch: runEpoch,
            reason: earlyReason,
          );
        }
      }
    }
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

  /// Rebinds a persisted journal owned by [from] to [to]; returns whether it
  /// rewrote.
  Future<bool> migrateJournalDeviceId({
    required String from,
    required String to,
  }) async {
    if (from.isEmpty) {
      throw ArgumentError.value(from, 'from', 'must not be empty');
    }
    if (to.isEmpty) {
      throw ArgumentError.value(to, 'to', 'must not be empty');
    }
    if (from == to) return false;
    return _serializeJournal(() async {
      try {
        final epoch = _planEpoch;
        final source = _plan ?? await _loadJournalRaw();
        if (epoch != _planEpoch) return false;
        if (source == null || source.deviceId != from) return false;
        final rewritten = WifiExportPlan(
          targetDir: source.targetDir,
          items: source.items,
          deviceId: to,
        );
        await _writeJournalRaw(rewritten);
        if (epoch != _planEpoch) {
          // A discard landed while this write was in flight: never restore
          // the discarded plan; remove the journal the stale write recreated
          // when the discard is still the latest plan boundary.
          if (_discardedEpoch == _planEpoch && _plan == null) {
            await _clearJournalRawQuiet();
          }
          return false;
        }
        if (_plan == null || identical(_plan, source)) _plan = rewritten;
        return true;
      } catch (_) {
        // _loadJournalRaw / _writeJournalRaw already logged one line.
        return false;
      }
    });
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
    _cancelBleCloseRetry();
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
      _emit(
        _progress.copyWith(
          phase: ExportPhase.idle,
          message: AppL10n.current.statusExportCancelled,
          clearAutoJoinStage: true,
          verifyingIntegrity: false,
        ),
      );
    }
    // UI cancellation must not wait for a pending TLS handshake, WebSocket
    // close frame, BLE reconnect or Wi-Fi disassociation.
    unawaited(
      _cleanupHotspotForSession(
        sessionToken: token,
        endpoint: _progress.endpoint,
        runEpoch: _cancelEpoch,
        reason: 'cancel',
      ).catchError((Object e) {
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

  /// Outcome of the last L / R cleanup, for UI attention state and tests.
  WifiLeaveResult? get lastLeaveOutcome => _lastLeaveOutcome;
  WifiRestoreResult? get lastRestoreOutcome => _lastRestoreOutcome;

  /// Retries L + R from the attention state (UI "Try again").
  Future<void> retryHotspotCleanup() {
    final token = _activeSessionToken;
    return _cleanupHotspotForSession(
      sessionToken: token,
      endpoint: _progress.endpoint,
      runEpoch: _cancelEpoch,
      reason: 'retry',
      forceRetry: true,
    );
  }

  /// Retries automatic joining for the current SoftAP endpoint (UI action).
  Future<void> retryAutoJoin() async {
    final token = _activeSessionToken;
    final runEpoch = _cancelEpoch;
    final ep = _progress.endpoint;
    if (ep == null || _sessionEnded(runEpoch, token)) return;
    if (autoJoiner == null || !autoJoinHotspot) return;
    // A previous failed/timeout attempt leaves `_autoJoinActive` set so any
    // cleanup restores defensively. A retry is a fresh join attempt, not a
    // leave/restore round: release the flag without running L/R. The session
    // journal/record stays untouched so teardown still cleans up if this
    // attempt (or an older in-flight call) lands.
    _autoJoinActive = false;
    _autoJoinOwnerToken = null;
    try {
      final result = await _autoJoinSoftAp(
        ep.ssid,
        ep.password,
        runEpoch,
        token,
      );
      if (_sessionEnded(runEpoch, token)) return;
      _emitForSession(
        token,
        _progress.copyWith(
          phase: ExportPhase.awaitJoin,
          message: result.message,
          autoJoinStage: result.autoJoinStage,
          clearAutoJoinStage: result.autoJoinStage == null,
          verifyingIntegrity: false,
        ),
      );
    } catch (e) {
      if (_sessionEnded(runEpoch, token)) return;
      _log('Wi-Fi auto-join retry failed: ${e.runtimeType}');
      _emitForSession(
        token,
        _progress.copyWith(
          phase: ExportPhase.awaitJoin,
          message: AppL10n.current.wifiProgressAutoJoinFailed(ep.ssid),
          clearAutoJoinStage: true,
          verifyingIntegrity: false,
        ),
      );
    }
  }

  /// Fast shutdown hook: ask the platform to disassociate now, keep journal.
  Future<void> leaveForShutdown() async {
    final joiner = autoJoiner;
    if (joiner == null) return;
    try {
      await joiner.leaveForShutdown();
    } catch (e) {
      _log('leaveForShutdown failed: ${e.runtimeType}');
    }
  }

  /// Startup recovery of a hotspot session journal left by a crash.
  Future<WifiRecoveryResult> recoverHotspotSession() async {
    final joiner = autoJoiner;
    if (joiner == null) {
      return const WifiRecoveryResult(WifiRecoveryOutcome.none);
    }
    try {
      final result = await joiner.recoverInterruptedSession();
      _lastLeaveOutcome = result.leaveResult;
      _lastRestoreOutcome = result.restoreResult;
      switch (result.outcome) {
        case WifiRecoveryOutcome.attention:
          _reportAttention(true);
          _startBleCloseRetry();
        case WifiRecoveryOutcome.unknown:
          break;
        case WifiRecoveryOutcome.restored ||
            WifiRecoveryOutcome.left ||
            WifiRecoveryOutcome.notOnHotspot ||
            WifiRecoveryOutcome.corruptDisconnected ||
            WifiRecoveryOutcome.none:
          _reportAttention(false);
          _cancelBleCloseRetry();
      }
      return result;
    } catch (e) {
      _log('hotspot recovery failed: ${e.runtimeType}');
      _reportAttention(true);
      _startBleCloseRetry();
      return const WifiRecoveryResult(WifiRecoveryOutcome.attention);
    }
  }

  /// Retries only L + R without an active export session (startup recovery
  /// attention state).
  Future<WifiRestoreResult> retryStartupHotspotRecovery() async {
    final joiner = autoJoiner;
    if (joiner == null) return WifiRestoreResult.noPreviousNetwork;
    try {
      // L step 2: close the device hotspot over BLE first, with the same
      // reconnect budget as an export teardown.
      await _closeDeviceWifiWithReconnect();
      final leave = await joiner.leave().timeout(autoJoinLeaveTimeout);
      _lastLeaveOutcome = leave;
      if (leave != WifiLeaveResult.left) {
        _reportAttention(true);
        _startBleCloseRetry();
        return WifiRestoreResult.failed;
      }
      final restore = await joiner
          .restorePrevious()
          .timeout(autoJoinRestoreTimeout);
      _lastRestoreOutcome = restore;
      if (restore == WifiRestoreResult.restored ||
          restore == WifiRestoreResult.left ||
          restore == WifiRestoreResult.notOnDeviceHotspot ||
          restore == WifiRestoreResult.noPreviousNetwork) {
        _reportAttention(false);
        _cancelBleCloseRetry();
      } else {
        _reportAttention(true);
        _startBleCloseRetry();
      }
      return restore;
    } catch (e) {
      _log('startup hotspot retry failed: ${e.runtimeType}');
      _reportAttention(true);
      _startBleCloseRetry();
      return WifiRestoreResult.failed;
    }
  }

  /// Clears a prepared session/journal after a user explicitly chooses manual
  /// mode without ever joining the hotspot.
  Future<void> clearPreparedHotspotSession() async {
    final joiner = autoJoiner;
    if (joiner == null) return;
    _autoJoinActive = false;
    _autoJoinOwnerToken = null;
    _hotspotSessionPrepared = false;
    _cancelBleCloseRetry();
    try {
      await joiner.clearSession();
    } catch (e) {
      _log('clear hotspot session failed: ${e.runtimeType}');
    }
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

  Future<void> dispose() async {
    _disposed = true;
    _cancelBleCloseRetry();
    await cancel();
    await _progressController.close();
  }
}
