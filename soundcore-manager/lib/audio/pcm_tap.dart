import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_log.dart';

/// Listener lifecycle of a [PcmTap]'s loopback server.
///
/// [idle] before [PcmTap.start] and after [PcmTap.dispose]; [binding] while
/// the first bind attempt is in flight; [listening] once a server socket is
/// accepting clients; [skipped] when the default port is skipped under the
/// test runner; [failed] after a failed bind, including every retry while the
/// tap stays alive (a retry never re-enters [binding]). This instance's own
/// state is the health precondition: another process listening on the same
/// port must not make this instance look ready.
enum PcmTapState { idle, binding, listening, skipped, failed }

/// Exposes decoded realtime PCM16 LE (48 kHz mono) over a loopback TCP socket.
///
/// A tiny macOS audio bridge connects to this socket and plays the PCM into
/// the virtual microphone, making the recorder usable as a microphone.
///
/// The App's ASR client is just another independent loopback client: it reads
/// its own copy of this stream and relays it to a user-configured HTTP/WS ASR
/// service (or to the optional local engine's loopback endpoint). The endpoint
/// never connects to port 17890 directly, and the ASR client itself spawns no
/// process; the local transcription engine is supervised separately (see
/// `platform/transcription_engine_service.dart`).
class PcmTap {
  PcmTap({
    this.port = defaultPort,
    this.slowClientLogOnly = false,
    this.slowClientProbeInterval = const Duration(seconds: 1),
    this.logSink,
    @visibleForTesting
    this.closeGracePeriod = const Duration(milliseconds: 250),
    @visibleForTesting this.readPendingBytesOverride,
  });

  /// Loopback port the macOS bridge connects to in normal use.
  static const int defaultPort = 17890;

  /// Send-buffer high-water mark for the slow-client eviction.
  ///
  /// Measured macOS cap on this machine was 146988 B; 128 KB is ~87% of it,
  /// i.e. a client whose kernel send queue is pinned at the cap. A healthy
  /// consumer (the bundled bridge, the App's ASR client session) drains the
  /// socket as fast as bytes arrive, so it stays near zero; only a peer that
  /// stops reading entirely — after which Dart's own buffer would grow
  /// unbounded (~5.6 MB/min, see `test/audio/pcm_tap_deferred_test.dart`) — can hold
  /// this level.
  static const int slowClientHighWaterMarkBytes = 128 * 1024;

  /// Consecutive 1 Hz high-water samples required before eviction.
  ///
  /// 10 s of *zero consumption* while audio is streaming is beyond any
  /// transient hiccup (engine restart, sleep/wake). The threshold is a
  /// conservative field value: until it is calibrated on a real device the
  /// [slowClientLogOnly] flag can turn the mechanism into observation-only.
  static const int slowClientStrikeLimit = 10;

  /// SOL_SOCKET/SO_NWRITE: bytes queued in the kernel send buffer and not yet
  /// handed to TCP — macOS semantics. Any read failure is fail-open (no
  /// eviction decision that sample), so a platform without this option never
  /// drops clients.
  static final RawSocketOption _soNWriteOption = RawSocketOption(
    0xffff, // SOL_SOCKET
    0x1024, // SO_NWRITE (macOS)
    Uint8List(4),
  );

  final int port;
  ServerSocket? _server;
  final Set<Socket> _clients = <Socket>{};

  final ValueNotifier<PcmTapState> _state = ValueNotifier<PcmTapState>(
    PcmTapState.idle,
  );
  bool _started = false;
  bool _disposed = false;
  Object? _lastError;
  int _consecutiveFailures = 0;
  Timer? _retry;

  // Static ownership of the default loopback port. In-app loopback clients
  // consult it, so a foreign listener on the port cannot make this instance
  // look healthy; only the most recently started default-port tap owns it.
  static PcmTap? _slotOwner;
  static PcmTapState _slotState = PcmTapState.idle;
  static bool _slotClosed = false;
  static PcmTapState? _slotOverride;

  /// Per-client backlog accounting, registered on accept and cleared in
  /// [_dropClient]/[dispose] so eviction and cleanup share one path.
  final Map<Socket, _ClientBacklog> _backlogs = <Socket, _ClientBacklog>{};

  /// Read subscriptions for the accepted sockets.
  ///
  /// A socket that is never listened to never observes EOF: a peer that
  /// half-closes (or dies idle) would stay in the broadcast set in CLOSE_WAIT,
  /// and the 1 Hz backlog watchdog would never stop. Every subscription is
  /// released in [_dropClient]/[dispose], so reclamation still has exactly one
  /// path.
  final Map<Socket, StreamSubscription<Uint8List>> _subscriptions =
      <Socket, StreamSubscription<Uint8List>>{};
  Timer? _backlogTimer;

  /// When true the eviction decision only logs「would evict」and keeps the
  /// client: the log-only transition for the un-calibrated SO_NWRITE
  /// threshold (injected [logSink] so Release keeps the log record).
  final bool slowClientLogOnly;

  /// Poll cadence for the backlog watchdog. 1 Hz in production; tests inject
  /// a fake clock by shrinking this instead of sleeping on real timing.
  final Duration slowClientProbeInterval;

  /// Injectable log target. Observation lines default to stderr;
  /// startup/listening failures route to [logAppError] so they survive a
  /// release build. Tests capture both through it.
  final void Function(String message)? logSink;

  /// Upper bound on the graceful socket close performed by [dispose].
  ///
  /// A peer that does not drain its connection is destroyed once this elapses,
  /// so app shutdown can never be held by a wedged client.
  @visibleForTesting
  final Duration closeGracePeriod;

  /// Test seam: replaces the [Socket.getRawOption] read so a unit test can
  /// pin a send-buffer level without a real non-reading peer.
  @visibleForTesting
  final int? Function(Socket socket)? readPendingBytesOverride;

  bool get enabled => _server != null;
  int get clientCount => _clients.length;

  /// Lifecycle state of this listener.
  ///
  /// Backed by a notifier that [dispose] never disposes, so late readers keep
  /// seeing [PcmTapState.idle] instead of touching a disposed notifier.
  ValueListenable<PcmTapState> get state => _state;

  /// Error of the most recent failed bind attempt, or null before the first
  /// failure and after a later success. [dispose] keeps the last error.
  Object? get lastError => _lastError;

  /// First retry delay after a failed bind; doubles per consecutive failure
  /// until [retryMaxDelay].
  static const Duration retryBaseDelay = Duration(milliseconds: 500);

  /// Upper bound on the retry delay, so a long-lived tap never backs off to
  /// minutes when the port becomes free later.
  static const Duration retryMaxDelay = Duration(seconds: 5);

  /// Retry delay after [failures] consecutive failed bind attempts (1-based):
  /// 500 ms, 1 s, 2 s, 4 s, then 5 s for every later failure. Counts below
  /// one are treated as the first failure.
  @visibleForTesting
  static Duration retryDelayFor(int failures) {
    final count = failures < 1 ? 1 : failures;
    final shift = (count - 1) > 20 ? 20 : count - 1;
    final delay = retryBaseDelay * (1 << shift);
    return delay > retryMaxDelay ? retryMaxDelay : delay;
  }

  /// Whether an in-app loopback client may open a new connection to [port].
  ///
  /// Only [defaultPort] is gated: any other port is always allowed. On the
  /// default port the answer comes from this instance's listener slot (or a
  /// test override), never from whatever else may be listening on the port,
  /// so a foreign listener can never make this app look healthy. A closed
  /// slot after the owner's [dispose] stays closed until another default-port
  /// tap starts.
  static bool clientMayConnect(int port) {
    if (port != defaultPort) return true;
    final override = _slotOverride;
    if (override != null) {
      return override != PcmTapState.binding && override != PcmTapState.failed;
    }
    if (_slotOwner != null) {
      return _slotState != PcmTapState.binding &&
          _slotState != PcmTapState.failed;
    }
    if (_slotClosed) return false;
    return true;
  }

  /// Owner-slot state for tests; the override is not applied.
  @visibleForTesting
  static PcmTapState get debugDefaultPortSlotStateForTesting =>
      _slotOwner == null ? PcmTapState.idle : _slotState;

  /// Forces the default-port answer for tests. Consulted before the owner
  /// slot and the closed flag.
  @visibleForTesting
  static void debugSetDefaultPortStateForTesting(PcmTapState state) {
    _slotOverride = state;
  }

  /// Clears the test override and restores the initial slot (no owner, idle,
  /// not closed).
  @visibleForTesting
  static void debugResetDefaultPortStateForTesting() {
    _slotOverride = null;
    _slotOwner = null;
    _slotState = PcmTapState.idle;
    _slotClosed = false;
  }

  @visibleForTesting
  static int decodeSoNWrite(Uint8List value) {
    if (value.length < 4) return 0;
    final bytes = ByteData.sublistView(value);
    return bytes.getUint32(0, Endian.host);
  }

  /// Pure eviction decision: [strikes] is the number of consecutive samples
  /// at or above the high-water mark. A failed backlog read never reaches
  /// here (fail-open), and [slowClientLogOnly] turns eviction into logging.
  @visibleForTesting
  bool shouldEvictSlowClient(int strikes) =>
      !slowClientLogOnly && strikes >= slowClientStrikeLimit;

  Future<void> start() async {
    if (_disposed || _started) return;
    // `_started` flips before the first await, so a second start() while
    // binding, listening, failed-with-retry or skipped can never open a
    // second bind or arm a second timer.
    _started = true;
    // Never bind the production port from a unit test: `flutter test` sets
    // FLUTTER_TEST=true, and a binding left over from a test would collide with
    // the running app/bridge. Explicit test ports (17891, 17892, ...) still
    // bind normally.
    if (port == defaultPort && Platform.environment['FLUTTER_TEST'] == 'true') {
      _claimDefaultPortSlot(PcmTapState.skipped);
      _state.value = PcmTapState.skipped;
      debugPrint('[PcmTap] skipped bind on $port under FLUTTER_TEST');
      return;
    }
    // Default-port taps own the slot from their first attempt onward; other
    // ports never write it.
    _claimDefaultPortSlot(PcmTapState.binding);
    _consecutiveFailures = 0;
    _state.value = PcmTapState.binding;
    await _bindAttempt();
  }

  /// Runs one bind attempt and settles the listener state for its outcome.
  ///
  /// Shared by the first attempt of [start] and every retry timer, so a
  /// retry never re-enters [PcmTapState.binding] and a first-attempt success
  /// is indistinguishable from a recovered one except for the recovery log.
  Future<void> _bindAttempt() async {
    try {
      final server = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
        shared: false,
      );
      if (_disposed) {
        // dispose() ran while this bind was in flight: a late listener must
        // never be stored, listened to, published or logged.
        try {
          await server.close();
        } catch (_) {}
        return;
      }
      final failedBefore = _consecutiveFailures;
      _consecutiveFailures = 0;
      _lastError = null;
      _server = server;
      server.listen((socket) {
        if (!identical(_server, server)) {
          // The listener was closed by [dispose] while this accept was in
          // flight; never add a peer to a torn-down tap.
          try {
            socket.destroy();
          } catch (_) {}
          return;
        }
        socket.setOption(SocketOption.tcpNoDelay, true);
        _clients.add(socket);
        _backlogs[socket] = _ClientBacklog();
        // Drain the read side: without a listener the accepted socket never
        // sees EOF, so an idle/half-closed peer would leak (CLOSE_WAIT), keep
        // the broadcast set non-empty and keep the watchdog alive. Client data
        // is discarded — the tap only ever writes.
        _subscriptions[socket] = socket.listen(
          (_) {},
          onDone: () => _dropClient(socket),
          onError: (Object error, StackTrace stackTrace) =>
              _dropClient(socket, error: error),
          cancelOnError: true,
        );
        _ensureBacklogTimer();
        stderr.writeln(
          '[PcmTap] client connected (${_clients.length}) '
          'id=${identityHashCode(this)}',
        );
        // A peer reset does not throw from add(): it completes `done` with a
        // SocketException. Consume that error here (an unhandled `done`
        // error becomes a zone-level uncaught exception) and drop the dead
        // client so the remaining clients keep receiving audio. The read
        // subscription above watches the same socket, but it does not consume
        // the write-sink error, so this consumer must stay.
        unawaited(
          socket.done.then<void>(
            (_) => _dropClient(socket),
            onError: (Object error, StackTrace stackTrace) =>
                _dropClient(socket, error: error),
          ),
        );
      }, onError: (Object e) => _logError('[PcmTap] accept error', e));
      debugPrint('[PcmTap] listening on 127.0.0.1:$port');
      if (failedBefore > 0) {
        _log(
          '[PcmTap] bind recovered on $port after $failedBefore failed attempts',
        );
      }
      _state.value = PcmTapState.listening;
      _publishDefaultPortSlot(PcmTapState.listening);
    } catch (e) {
      if (_disposed) return;
      _lastError = e;
      _consecutiveFailures++;
      final failures = _consecutiveFailures;
      // Sample the bind-failure log on the 1, 2, 3, 12, 24, 36, ... failure
      // schedule so a port stuck for a long time cannot flood the durable log
      // while the first attempts stay visible.
      if (failures == 1 ||
          failures == 2 ||
          failures == 3 ||
          failures % 12 == 0) {
        _logError('[PcmTap] bind failed on $port', e);
      }
      _state.value = PcmTapState.failed;
      _publishDefaultPortSlot(PcmTapState.failed);
      _retry?.cancel();
      _retry = Timer(retryDelayFor(failures), () {
        _retry = null;
        if (_disposed) return;
        unawaited(_bindAttempt());
      });
    }
  }

  /// Makes this tap the owner of the default-port slot.
  void _claimDefaultPortSlot(PcmTapState state) {
    if (port != defaultPort) return;
    _slotOwner = this;
    _slotState = state;
    _slotClosed = false;
  }

  /// Updates the slot for this tap's own transitions; an owner that was
  /// superseded by a newer default-port tap is ignored.
  void _publishDefaultPortSlot(PcmTapState state) {
    if (port != defaultPort || !identical(_slotOwner, this)) return;
    _slotState = state;
  }

  /// Closes the slot when the current owner is disposed; a previous owner's
  /// dispose never touches a slot another tap has since claimed.
  void _releaseDefaultPortSlot() {
    if (port != defaultPort || !identical(_slotOwner, this)) return;
    _slotOwner = null;
    _slotState = PcmTapState.idle;
    _slotClosed = true;
  }

  void _send(Socket socket, Uint8List pcm) {
    try {
      // Don't call flush() per frame: an in-flight flush makes the next
      // flush throw "StreamSink is bound to a stream", which would drop the
      // client. Socket.add() already sends asynchronously.
      socket.add(pcm);
    } catch (e) {
      _dropClient(socket, error: e);
    }
  }

  void write(Uint8List pcm) {
    if (_clients.isEmpty || pcm.isEmpty) return;
    if (_clients.length == 1) {
      _send(_clients.first, pcm);
      return;
    }
    for (final socket in _clients.toList(growable: false)) {
      _send(socket, pcm);
    }
  }

  /// 1 Hz backlog watchdog, fully off the [write] hot path.
  ///
  /// Reads the kernel send queue (SO_NWRITE) per client and evicts a client
  /// that stays at the high-water mark for [slowClientStrikeLimit] consecutive
  /// samples. A read failure is fail-open: the sample is skipped, the client
  /// is never dropped because the level could not be observed.
  void _pollBacklog() {
    if (_clients.isEmpty) return;
    for (final socket in _clients.toList(growable: false)) {
      final state = _backlogs[socket];
      if (state == null) continue;
      int? pending;
      try {
        final read = readPendingBytesOverride;
        pending = read != null
            ? read(socket)
            : decodeSoNWrite(socket.getRawOption(_soNWriteOption));
      } catch (_) {
        // Fail-open: no evidence this sample, no eviction decision.
        continue;
      }
      if (pending == null) continue;
      if (pending >= slowClientHighWaterMarkBytes) {
        state.strikes++;
        if (shouldEvictSlowClient(state.strikes)) {
          _log(
            '[PcmTap] evicting slow client: pending=${pending}B '
            'strikes=${state.strikes}-of-$slowClientStrikeLimit '
            'clients=${_clients.length}',
          );
          // Exactly-once removal: eviction goes through the same path as a
          // write error or peer close.
          _dropClient(socket, error: 'slow client backlog eviction');
          continue;
        }
        if (state.strikes == 1) {
          _log(
            '[PcmTap] slow client backlog detected: pending=${pending}B '
            '(evict after $slowClientStrikeLimit consecutive samples, '
            'logOnly=$slowClientLogOnly)',
          );
        }
        if (slowClientLogOnly && state.strikes == slowClientStrikeLimit) {
          // The log-only transition must still record what it would have
          // done, so a field log can calibrate the threshold before the
          // eviction is armed.
          _log(
            '[PcmTap] log-only: would evict slow client now '
            '(pending=${pending}B, strikes=${state.strikes})',
          );
        }
      } else {
        if (state.strikes > 0) {
          _log(
            '[PcmTap] slow client recovered: pending=${pending}B after '
            '${state.strikes} high samples',
          );
        }
        state.strikes = 0;
      }
    }
  }

  /// Starts the 1 Hz watchdog with the first client and stops it with the
  /// last one, so an idle tap runs no timer at all.
  void _ensureBacklogTimer() {
    if (_backlogTimer != null) return;
    _backlogTimer = Timer.periodic(slowClientProbeInterval, (_) {
      _pollBacklog();
    });
  }

  void _cancelBacklogTimerIfIdle() {
    if (_clients.isNotEmpty) return;
    _backlogTimer?.cancel();
    _backlogTimer = null;
  }

  void _log(String message) {
    final sink = logSink;
    if (sink != null) {
      sink(message);
      return;
    }
    stderr.writeln(message);
  }

  /// Records a startup/listening failure in the durable app log.
  ///
  /// `debugPrint` is a no-op in release builds, so a port conflict or an accept
  /// failure would otherwise leave no trace in a field log. An injected
  /// [logSink] still wins (tests capture the line); the default routes to
  /// [logAppError], which appends to the shared log file in release builds.
  void _logError(String message, Object error) {
    final sink = logSink;
    if (sink != null) {
      sink('$message: $error');
      return;
    }
    logAppError(message, error);
  }

  /// Removes [socket] from the broadcast set exactly once and releases it.
  ///
  /// Also releases the read subscription so a socket reaped by EOF, reset,
  /// write error or eviction leaves nothing behind.
  ///
  /// [error] is set when the connection failed (peer reset / closed sink /
  /// backlog eviction) instead of closing cleanly; the failure is logged so
  /// field logs still explain why a client disappeared.
  void _dropClient(Socket socket, {Object? error}) {
    final removed = _clients.remove(socket);
    _backlogs.remove(socket);
    final subscription = _subscriptions.remove(socket);
    if (subscription != null) {
      try {
        unawaited(subscription.cancel());
      } catch (_) {
        // Already closed; the socket is destroyed below either way.
      }
    }
    _cancelBacklogTimerIfIdle();
    if (!removed) return;
    if (error != null) {
      stderr.writeln(
        '[PcmTap] write error: $error id=${identityHashCode(this)}',
      );
    }
    stderr.writeln('[PcmTap] client disconnected (${_clients.length})');
    try {
      socket.destroy();
    } catch (_) {}
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _state.value = PcmTapState.idle;
    _retry?.cancel();
    _retry = null;
    // The owner's dispose closes the default-port slot so in-app clients stop
    // reconnecting to a port this instance no longer listens on; a tap that
    // never started, or one superseded by a newer default-port tap, leaves
    // the slot untouched.
    _releaseDefaultPortSlot();
    _backlogTimer?.cancel();
    _backlogTimer = null;
    _backlogs.clear();
    final server = _server;
    _server = null;
    await server?.close();
    // Cancelling only shuts the read direction down; the socket is still
    // closed gracefully below.
    for (final subscription in _subscriptions.values.toList(growable: false)) {
      try {
        unawaited(subscription.cancel());
      } catch (_) {
        // Already closed; the close below still applies.
      }
    }
    _subscriptions.clear();
    final sockets = _clients.toList(growable: false);
    _clients.clear();
    await Future.wait(sockets.map(_closeWithGrace));
  }

  /// Closes [socket] gracefully, destroying it if the peer does not let the
  /// close finish within [closeGracePeriod].
  Future<void> _closeWithGrace(Socket socket) async {
    try {
      await socket.close().timeout(closeGracePeriod);
    } catch (_) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }
}

/// Per-client eviction bookkeeping: consecutive 1 Hz samples at/above the
/// send-buffer high-water mark. Reset to zero on any observed level below
/// the mark; a failed read leaves it untouched (fail-open).
class _ClientBacklog {
  int strikes = 0;
}
