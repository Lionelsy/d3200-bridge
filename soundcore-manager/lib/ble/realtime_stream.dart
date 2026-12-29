import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../crypto/device_crypto.dart';
import '../l10n/app_l10n.dart';
import '../platform/app_paths.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../state/export_catalog.dart';
import 'ble_error_text.dart';
import 'emit_throttle.dart';

part 'realtime_stream/models.dart';
part 'realtime_stream/file_key_store.dart';
part 'realtime_stream/session_start.dart';
part 'realtime_stream/packet_session.dart';
part 'realtime_stream/finalize_lifecycle.dart';

/// Whether a successful realtime sink open starts a new recording or appends
/// to a paused session of the same take.
enum RealtimeSessionStart { fresh, continuation }

/// Reports each successful realtime sink open to the owner.
///
/// The owner resets decoder state on [RealtimeSessionStart.fresh] and keeps
/// it continuous on [RealtimeSessionStart.continuation].
typedef RealtimeSessionOpened = void Function(RealtimeSessionStart start);

/// Automatic realtime audio pull over BLE (Feishu `acquireRealtimeAudioData`).
///
/// Does **not** use SoftAP. Feishu sends `startTransportAudioFile` with
/// `realtimeFlag=1` and `preferSpp=false` → BLE notify slices while recording.
class RealtimeBleStream {
  RealtimeBleStream({
    required this.packets,
    required this.write,
    required this.crypto,
    this.onDecryptedFrame,
    this.onSessionOpened,
    this.writeGuarded,
    this.headBoundaryTimeout = const Duration(seconds: 1),
  }) {
    // Listen from construction, not from the first start: a `1A/06` and a
    // stale transport tail can arrive while the controller is still wiring
    // its own listeners. The ownership rules below must see every frame, and
    // a `1A/06` alone must never start a session (only the controller may).
    _sub = packets.listen(_onPacket);
  }

  final Stream<DecodedPacket> packets;
  final Future<void> Function(List<int> frame) write;

  /// Optional guarded transport write (the shared wire arbiter).
  ///
  /// The guard is evaluated immediately before the frame reaches the wire;
  /// when it is false the write must be cancelled without writing. When this
  /// is null the same guard is checked here before and after [write].
  final RealtimeGuardedWrite? writeGuarded;

  final DeviceCrypto crypto;

  /// Invoked for each decrypted 160-B Opus frame (realtime ASR hook).
  final void Function(Uint8List frame)? onDecryptedFrame;

  /// Invoked once per successful sink open with the session-start decision.
  ///
  /// Runs synchronously inside the open, before any frame of the session can
  /// leave through [onDecryptedFrame]. Kept open sinks and in-place re-arms
  /// report nothing.
  final RealtimeSessionOpened? onSessionOpened;

  /// How long a takeover-started session waits for the `1A/07` head before it
  /// falls back to accepting plaintext slices as `integritySuspect`.
  final Duration headBoundaryTimeout;

  final _stateController = StreamController<RealtimeStreamState>.broadcast();
  Stream<RealtimeStreamState> get stateStream => _stateController.stream;

  RealtimeStreamState _state = const RealtimeStreamState();
  RealtimeStreamState get state => _state;

  /// Leading + trailing merge window for pure byte-progress states.
  @visibleForTesting
  Duration progressStateInterval = const Duration(milliseconds: 100);

  /// Test seam awaited by finalize between its synchronous detach and the
  /// sink flush/close, so a test can hold that wait open deterministically.
  @visibleForTesting
  Future<void> Function()? debugFinalizeBarrier;

  late final EmitThrottle<RealtimeStreamState> _progressThrottle = EmitThrottle(
    interval: progressStateInterval,
    deliver: _deliver,
  );

  /// Last state actually handed to listeners.
  RealtimeStreamState _deliveredState = const RealtimeStreamState();

  StreamSubscription<DecodedPacket>? _sub;
  IOSink? _sink;
  String? _path;
  int? _fileId;
  int _received = 0;
  bool _decryptOn = false;
  bool _undecryptableLogged = false;

  /// True after a keyed `1A07` head failed to initialise its file decryptor
  /// (or a persisted key could not be restored on resume). Such a session is
  /// fail-closed: ciphertext must never fall through the `0xbc` plaintext
  /// heuristic and the take can never be published as complete.
  bool _keyedHeadRejected = false;

  /// File IDs known to have used encryption in this process. Cleared when a
  /// fresh take opens the same id so a resumed encrypted take whose key is
  /// missing still fails closed instead of accepting ~1/256 `0xbc` ciphertext.
  final Set<int> _encryptedFileIds = <int>{};

  /// Payload hash per sequence number already written in this session.
  ///
  /// A retransmitted slice (same sequence, same bytes) is dropped instead of
  /// appended twice. The same sequence with *different* bytes cannot be
  /// resolved locally: the first copy is kept and the session becomes
  /// [RealtimeStreamState.integritySuspect] so it is never published as a
  /// complete take. The map is kept for a pause/resume of the same file and
  /// cleared when a different file opens.
  final Map<int, int> _seenSeqHashes = <int, int>{};

  /// Insertion order for [_seenSeqHashes]. BLE retransmits arrive within a few
  /// seconds, so only the newest [seenSeqWindow] sequence ids need identity
  /// tracking; keeping every 20 ms slice for a two-hour take grew this map to
  /// ~360k entries (~20–30 MB) and made GC pressure part of the audio path.
  final ListQueue<int> _seenSeqOrder = ListQueue<int>();
  static const int seenSeqWindow = 4096;

  /// File that owns [_seenSeqHashes]/[_seenSeqOrder]. It outlives a pause
  /// finalize so reopening the same file does not forget recent retransmits;
  /// a different file id starts a fresh window.
  int? _dedupFileId;

  @visibleForTesting
  int get seenSeqCount => _seenSeqHashes.length;

  /// Next sequence number expected in the export (anchor for fresh/resume).
  ///
  /// Null means "legacy unanchored resume": the first written slice
  /// establishes the baseline without counting a gap (historical behavior).
  int? _expectedSeq;
  int _sequenceGaps = 0;

  /// Whether at least one slice was written in the current session; the first
  /// written slice that skips the anchored sequence makes the session suspect.
  bool _acceptedAnySliceThisSession = false;

  /// Dropped slices (no key / undecryptable / plaintext check failed) that
  /// were counted as gaps and have not been recovered by a later retransmit
  /// of the same sequence. Unresolved entries block complete publication.
  final Set<int> _unresolvedDroppedSeqs = <int>{};
  bool _resumedSession = false;
  final _fileKeys = RealtimeFileKeyStore();
  bool _starting = false;
  Timer? _idleFinalizeTimer;

  /// Take identity recorded when a file's sink was opened.
  ///
  /// A resume may append only when its [RealtimeStartMode.resume] token matches
  /// the token that opened the existing file. A fresh take (or a token
  /// mismatch) quarantines the old file instead. A null value is a real
  /// identity (legacy/device-key sessions), so [containsKey] distinguishes
  /// "never seen" from "opened without a token".
  final Map<int, int?> _fileTakeTokens = <int, int?>{};

  /// Monotonic fresh-open generation, one per file id.
  ///
  /// The value is bumped synchronously when a new take opens the id in
  /// [RealtimeStartMode.fresh] and is never pruned (same contract as
  /// [_fileTakeTokens]). A derived artifact (the controller's WAV conversion)
  /// captures it before it starts and re-reads it after its last await: an
  /// output produced from an older take's `.opus` sees a different value and
  /// must not be published under the reused id. `0` means "this process never
  /// fresh-opened the id".
  int _freshOpenSeq = 0;
  final Map<int, int> _freshOpenEpochs = <int, int>{};

  /// Quarantine target of the previous take's canonical file for the current
  /// session, or a reuse signal when only same-id sidecars existed.
  String? _quarantinedPath;

  /// File id that owns [_quarantinedPath]. A fresh open can fail after the
  /// quarantine and before `_fileId` is assigned; its `start_failed` final must
  /// still name the file id so the controller can retire the old take.
  int? _quarantinedFileId;

  /// True for a session opened as a new take. A `1A/07` head received at or
  /// before [_startWriteRxSeq] is a stale tail from the previous take and must
  /// not initialise this file's key or clear its head barrier.
  bool _freshTake = false;

  /// The controller could not prove this session continues any known take.
  /// Carried on every state of the current session; never conflated with
  /// [integritySuspect] (a complete-looking mirror is still not delete proof).
  bool _identityUnproven = false;

  /// Latest file requested while another start was still in flight.
  ///
  /// `startForFile` used to drop such a request (`if (_starting) return`), so
  /// the newer file's slices were appended to the previous export. The newest
  /// request now wins and starts as soon as the in-flight attempt settles.
  int? _pendingStartFileId;

  /// Open mode and take identity saved with [_pendingStartFileId].
  RealtimeStartMode? _pendingStartMode;
  int? _pendingStartTakeToken;
  bool _pendingStartIdentityUnproven = false;

  /// File id whose start is currently opening its append sink.
  ///
  /// A `1A/06` announces the new file and the device sends the first `1A/08`
  /// slices in the same burst, before the asynchronous directory probe and
  /// `openWrite` have produced a sink. Those slices carry no file id but
  /// follow the announcement, so they belong to the announced file; they are
  /// held here and written once the transport is proven to be ours instead of
  /// being dropped or attributed to an older take.
  int? _startingFileId;

  /// Generation of the start attempt that owns [_startingFileId].
  ///
  /// A newer start (or [cancelTransportTakeover]) advances [_startEpoch]; a
  /// slice that arrives for a superseded start can then never be
  /// buffered/replayed. A stop is covered by [_startingStopRequests].
  int? _startingEpoch;

  /// Take identity of the start attempt that owns [_startingFileId].
  int? _startingTakeToken;

  /// Receive sequence at the moment the current start was requested. A slice
  /// received before the request cannot belong to it.
  int? _startingRxSeq;

  /// [_stopRequests] at the moment the current start was requested. A stop
  /// that landed afterwards invalidates pending-slice admission even before
  /// the aborted start's `_openSession` resumes.
  int? _startingStopRequests;

  /// Identity of the latest `1A/06` announcement (transport ownership hint).
  int? _announcedFileId;

  /// Receive sequence of that `1A/06`. Only slices received *after* the
  /// announcement may be attributed to the announced file.
  int? _announcedRxSeq;

  /// Monotonic receive order for packets/fakes without an `rxSeq`.
  int _arrivalSeq = 0;

  /// Receive sequence of the most recent transport packet.
  int _lastRxSeq = 0;

  /// Slices buffered while their file's sink was opening / its `1A/07` start
  /// was not on the wire yet. Capped so a misbehaving device cannot grow it
  /// without bound.
  final List<_PendingSlice> _pendingSlices = <_PendingSlice>[];
  static const int _maxPendingSlices = 64;

  /// File that may own a slice received in the current no-transport window
  /// (set by [_admitPendingSlice] and consumed by [_onSlice]).
  int? _pendingSliceTarget;

  /// Start attempt and take identity that admitted [_pendingSliceTarget].
  int? _pendingSliceStartEpoch;
  int? _pendingSliceTakeToken;

  /// Monotonic generation of the session state machine.
  ///
  /// Bumped when a new sink is opened and when a finalize detaches one. A
  /// finalize that finishes closing an older sink after the generation moved
  /// on must not publish its (now stale) state or clear the new file key.
  int _sessionEpoch = 0;

  /// Invalidates the pause settle timer armed by [onRecordingStopped].
  int _pauseArmToken = 0;

  /// Number of explicit [stop] calls.
  ///
  /// A start that was already in flight when `stop()` ran must not go live
  /// afterwards (the same way a queued start is cleared); the start captures
  /// this counter and abandons itself when it moved.
  int _stopRequests = 0;

  /// Invalidates pending-slice admission for an aborted start.
  int _startEpoch = 0;

  /// True once this stream's own `1A/07` realtime start command was written.
  ///
  /// `1A/08` slices and `1A/0A` done frames carry no file id. A done that
  /// arrives while a start is still in flight (for example the tail of an
  /// abandoned offline pull) must not finalize the half-open session.
  bool _transportOwned = false;

  /// Active transport-takeover scopes (see [beginTransportTakeover]).
  int _takeoverDepth = 0;
  int _takeoverTokenSeq = 0;
  final Set<int> _takeoverTokens = <int>{};

  /// Token whose start has not consumed it yet. While this is non-null a
  /// `1A/06` cannot re-announce a file and pending slices are not cached.
  int? _pendingTakeoverBarrier;

  /// Takeover token attached to a deferred start.
  int? _pendingStartTakeoverToken;

  /// A takeover start must not accept any slice before a matching `1A/07`
  /// head arrives. The head proves the device is now streaming the requested
  /// file; the stop/drain that preceded the start only removed the old
  /// transport from the wire.
  bool _requireHeadBoundary = false;

  /// Receive sequence at which the current `1A/07` start was put on the wire.
  /// A head received at or before this point is a stale tail, not the answer
  /// to this start.
  int _startWriteRxSeq = 0;

  Timer? _headBoundaryTimer;

  /// True when this session was opened by a takeover start. Its `1A/0A` may
  /// be a stale tail, so the controller's stop/status path must finalize it.
  bool _takeoverSession = false;

  /// True when the local bytes cannot be proven to form one contiguous take.
  bool _integritySuspect = false;

  /// True when a sink open/write/flush/close failed for the live session.
  ///
  /// `IOSink.add` never throws: an async open failure (e.g. a missing
  /// directory) or a disk-full write only surfaces on `IOSink.done` or when
  /// finalize flushes/closes the sink. Such a session must not be published
  /// as a complete save, so the failure is folded into the suspect decision.
  /// Setters are guarded by the session epoch so a stale tail cannot leak the
  /// flag into a superseding session.
  bool _writeFailed = false;

  /// Pending write of the per-file key material. [RealtimeFileKeyStore.write]
  /// is asynchronous; a pause finalize must not clear the in-memory decryptor
  /// before the persisted copy is safely on disk, otherwise a resume (which
  /// receives no new `1A/07` head) cannot decrypt the appended slices.
  Future<void>? _fileKeyWrite;

  Future<String?>? _finalizeInFlight;

  void _log(String m) => debugPrint('[Realtime] $m');

  void _emit(RealtimeStreamState s) {
    _state = s;
    if (_stateController.isClosed) return;
    if (_isProgressOnly(_deliveredState, s)) {
      _progressThrottle.submit(s);
      return;
    }
    _progressThrottle.reset();
    _deliver(s);
  }

  void _deliver(RealtimeStreamState s) {
    _deliveredState = s;
    if (!_stateController.isClosed) _stateController.add(s);
  }

  /// True when [next] changes only the byte counter or the progress text and
  /// every semantic field matches [previous].
  static bool _isProgressOnly(
    RealtimeStreamState previous,
    RealtimeStreamState next,
  ) {
    return previous.active == next.active &&
        previous.fileId == next.fileId &&
        previous.path == next.path &&
        previous.finalizeReason == next.finalizeReason &&
        previous.sequenceGaps == next.sequenceGaps &&
        previous.resumedSession == next.resumedSession &&
        previous.integritySuspect == next.integritySuspect &&
        previous.identityUnproven == next.identityUnproven &&
        previous.takeToken == next.takeToken &&
        previous.quarantinedPath == next.quarantinedPath &&
        previous.messageKey == next.messageKey;
  }

  // ── Transport takeover (owned by the controller) ─────────────────────

  /// Mark the start of a stop/drain/takeover sequence for the transport.
  ///
  /// The controller calls this before `1A/11`; the returned token must be
  /// handed to [startForFile] when the live session actually starts, or
  /// released with [cancelTransportTakeover] when it does not. While a
  /// takeover scope is active a `1A/06` is ignored and no pending slice is
  /// cached — a fresh `1A/07` head is required before any audio is accepted.
  int beginTransportTakeover() {
    final token = ++_takeoverTokenSeq;
    _takeoverTokens.add(token);
    _takeoverDepth++;
    _pendingTakeoverBarrier = token;
    _log('transport takeover begin token=$token depth=$_takeoverDepth');
    return token;
  }

  /// End the slice-drop scope of [token] without clearing its head barrier.
  ///
  /// The barrier is bound to the eventual [startForFile] (which consumes it),
  /// so ending the scope must not let an unrelated later start inherit it.
  void endTransportTakeover(int token) {
    if (_takeoverTokens.remove(token) && _takeoverDepth > 0) {
      _takeoverDepth--;
    }
    _log('transport takeover end token=$token depth=$_takeoverDepth');
  }

  /// Drop a takeover that never started.
  ///
  /// The controller calls this when no `startForFile(takeoverToken:)` will
  /// follow. It must not clear a head barrier that belongs to another,
  /// already-started session.
  void cancelTransportTakeover(int token) {
    if (_takeoverTokens.remove(token) && _takeoverDepth > 0) {
      _takeoverDepth--;
    }
    if (_pendingTakeoverBarrier == token) {
      _pendingTakeoverBarrier = null;
      _startEpoch++;
      _log('transport takeover cancelled token=$token');
    }
    if (_pendingStartTakeoverToken == token) {
      _pendingStartFileId = null;
      _pendingStartMode = null;
      _pendingStartTakeToken = null;
      _pendingStartTakeoverToken = null;
      _pendingStartIdentityUnproven = false;
    }
  }

  /// Take identity that opened [fileId]'s current canonical export, if any.
  ///
  /// The controller uses this for a background/pre-start resume: that file
  /// belongs to the older take, so the resume must present the identity the
  /// stream already recorded (or null when it never saw one) instead of the
  /// new take's token.
  int? takeTokenForFile(int fileId) => _fileTakeTokens[fileId];

  /// Whether the stream already recorded an identity for [fileId].
  ///
  /// A null value is a real identity (legacy), so callers must use this rather
  /// than comparing [takeTokenForFile] with null.
  ///
  /// The map is never pruned: a token stays here after the session finalized.
  /// Use [isFileLive] when the question is "is this file still being written
  /// by that take right now".
  bool hasTakeTokenForFile(int fileId) => _fileTakeTokens.containsKey(fileId);

  /// Fresh-open generation of [fileId] (0 when it was never fresh-opened).
  ///
  /// Bumped before a fresh open quarantines the previous take's exports, so a
  /// conversion that finished earlier is already visible to that scan and one
  /// that finishes later re-reads this value and quarantines its own output.
  /// A resume/legacy open never bumps it.
  int freshOpenEpochForFile(int fileId) => _freshOpenEpochs[fileId] ?? 0;

  /// Whether [fileId]'s sink is open and belongs to the active session.
  ///
  /// This is the only in-process "the take never finalized" proof. A long
  /// pause closes the sink (the controller then sees `false`), while a token
  /// recorded earlier would still look present.
  bool isFileLive(int fileId) =>
      _state.active && _fileId == fileId && _sink != null;

  /// Restores the identity a previous process recorded for [fileId].
  ///
  /// Used by a cold resume: the stream map is empty after a restart, so the
  /// controller seeds the journal's token before asking for a resume. A token
  /// the stream already recorded for a live session is never overwritten.
  void seedTakeTokenForFile(int fileId, int? takeToken) {
    if (takeToken == null) return;
    _fileTakeTokens.putIfAbsent(fileId, () => takeToken);
    _log('seed take identity file=$fileId token=$takeToken');
  }

  // ── Live session start ───────────────────────────────────────────────

  /// Start (or switch to) streaming [fileId] over BLE with realtimeFlag=1.
  ///
  /// Legacy entry point: it keeps the pre-token append semantics and is only
  /// used by direct/test callers. Production starts go through
  /// [startForFileWithMode] so a new take never appends an old file.
  Future<void> startForFile(int fileId, {int? takeoverToken}) =>
      startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.legacy,
        takeoverToken: takeoverToken,
      );

  /// Start (or switch to) streaming [fileId] with an explicit open mode.
  ///
  /// [mode] is the append/fresh authority; [takeToken] records which take owns
  /// the file so a later resume can prove it continues the same take. A
  /// request that arrives while another start is in flight is not dropped: the
  /// latest file id/mode/token is kept and started once the current attempt
  /// settles.
  ///
  /// [takeoverToken] comes from [beginTransportTakeover]. That start requires
  /// a matching `1A/07` head before any slice is written; a start without the
  /// token must never claim a session that was opened for a takeover.
  Future<void> startForFileWithMode(
    int fileId, {
    required RealtimeStartMode mode,
    int? takeToken,
    int? takeoverToken,
    bool identityUnproven = false,
  }) async {
    if (takeoverToken != null && _pendingTakeoverBarrier != takeoverToken) {
      _log(
        'start for $fileId ignored: takeover token $takeoverToken '
        'is no longer pending',
      );
      return;
    }
    if (_starting) {
      final superseded = _pendingStartTakeoverToken;
      if (superseded != null && superseded != takeoverToken) {
        cancelTransportTakeover(superseded);
      }
      _pendingStartFileId = fileId;
      _pendingStartMode = mode;
      _pendingStartTakeToken = takeToken;
      _pendingStartTakeoverToken = takeoverToken;
      _pendingStartIdentityUnproven = identityUnproven;
      _log('start for $fileId deferred until the in-flight start settles');
      return;
    }
    if (takeoverToken == null &&
        _fileId == fileId &&
        _state.active &&
        _sink != null) {
      if (_sessionCompatible(fileId, mode, takeToken)) {
        _log('already streaming file $fileId');
        // A live session for this file is the re-arm; any pause settle armed
        // before the start completed is stale.
        final replayed = _replayPendingSlices(fileId);
        _disarmPauseFinalize();
        if (replayed > 0) {
          _emit(
            _state.copyWith(
              active: true,
              fileId: fileId,
              path: _path,
              bytesReceived: _received,
              message: AppL10n.current.realtimeReceiving(
                (_received / 1024).toStringAsFixed(1),
              ),
              messageKey: RealtimeStreamState.progressMessageKey,
              sequenceGaps: _sequenceGaps,
              resumedSession: _resumedSession,
              integritySuspect: _integritySuspect,
              identityUnproven: _identityUnproven,
              takeToken: _currentTakeToken,
              quarantinedPath: _quarantinedPath,
              clearFinalizeReason: true,
              clearTakeToken: _currentTakeToken == null,
              clearQuarantinedPath: _quarantinedPath == null,
            ),
          );
        }
        return;
      }
      // A new take (or a resume whose identity cannot be proven) owns the same
      // file id while the old session is still live: it must not inherit that
      // sink. The supersede finalize publishes no path, then the fresh open
      // quarantines the old bytes below.
      _log('file $fileId is live for another take; supersede it');
    }

    _starting = true;
    final attemptEpoch = ++_startEpoch;
    _startingEpoch = attemptEpoch;
    _startingTakeToken = takeToken;
    // Fresh opens invalidate every head received before this request; a
    // previous take's head is not a key for this file.
    _freshTake = mode == RealtimeStartMode.fresh;
    if (_freshTake) _startWriteRxSeq = _lastRxSeq;
    // Announce the target before the (possibly awaited) switch finalize: the
    // device sends the new file's first slices right behind its 1A/06, while
    // the old sink is still closing.
    _startingFileId = fileId;
    _startingRxSeq = _lastRxSeq;
    _startingStopRequests = _stopRequests;
    // A previous take's 1A06 announcement must never admit slices into this
    // new session; only an announcement received after this request counts.
    _clearAnnouncement();
    if (takeoverToken != null) {
      // Consume the token only now that this attempt really starts. Until a
      // matching head arrives no slice may enter the new export.
      _pendingTakeoverBarrier = null;
      if (_takeoverTokens.remove(takeoverToken) && _takeoverDepth > 0) {
        _takeoverDepth--;
      }
      _takeoverSession = true;
      _requireHeadBoundary = true;
      _integritySuspect = true;
      _headBoundaryTimer?.cancel();
      _headBoundaryTimer = null;
      _log('start for $fileId consumes takeover token=$takeoverToken');
    } else {
      _takeoverSession = false;
      _requireHeadBoundary = false;
      _integritySuspect = false;
      _headBoundaryTimer?.cancel();
      _headBoundaryTimer = null;
    }
    // Pending slices for this file were received before this attempt; they
    // belong to the previous session and must never be replayed into it.
    _pendingSlices.removeWhere((pending) => pending.fileId == fileId);
    final stopRequests = _stopRequests;
    IOSink? openedSink;
    int? openedEpoch;
    Object? failure;
    StackTrace? failureStack;
    try {
      // A finalize that is still closing/renaming the previous export must
      // finish before a new sink may open the same path; otherwise a suspect
      // rename could steal the new session's file.
      final closing = _finalizeInFlight;
      if (closing != null) await closing;
      if (_fileId == fileId &&
          _sink != null &&
          !_sessionCompatible(fileId, mode, takeToken)) {
        // Same id, different take: finish the live session without publishing
        // its path, then open the file fresh (the old bytes are quarantined by
        // `_openSession`).
        await _finalize(
          keepActive: false,
          reason: RealtimeStreamState.takeSupersededFinalizeReason,
          clearPending: false,
        );
      }
      if (_fileId != null && _fileId != fileId) {
        // Switch file: finalize the previous sink first. A newer pending
        // request must survive this finalize, so pending is not cleared here.
        await _finalize(
          keepActive: false,
          reason: 'switch',
          clearPending: false,
        );
      }
      if (stopRequests != _stopRequests) {
        // stop() landed while the previous sink was closing; it wins over
        // this start.
        _log('start for $fileId abandoned (stop requested)');
      } else {
        if (await _openSession(
          fileId,
          mode: mode,
          takeToken: takeToken,
          identityUnproven: identityUnproven,
        )) {
          openedSink = _sink;
          openedEpoch = _sessionEpoch;
          final startOffset = _received;
          if (!_startStillOurs(
            fileId: fileId,
            sink: openedSink,
            epoch: openedEpoch,
            stopRequests: stopRequests,
          )) {
            _log('start for $fileId superseded right after opening its sink');
            if (openedSink != null) {
              await _abandonOpenSink(openedSink, fileId, openedEpoch);
            }
          } else {
            // Until this 1A/07 start is on the wire the transport is not
            // proven to belong to this session (a paused re-arm keeps the
            // same sink). Slices that race the write are held, not written.
            _transportOwned = false;
            _startWriteRxSeq = _lastRxSeq;
            final sink = openedSink;
            final epoch = openedEpoch;
            await _writeStartFrame(
              DeviceCommands.startTransportAudioFile(
                fileId: fileId,
                alreadyTransferred: startOffset,
                realtimeFlag: 1,
              ),
              () => _startStillOurs(
                fileId: fileId,
                sink: sink,
                epoch: epoch,
                stopRequests: stopRequests,
              ),
            );
            if (_startStillOurs(
              fileId: fileId,
              sink: sink,
              epoch: epoch,
              stopRequests: stopRequests,
            )) {
              _transportOwned = true;
              // A pause/stop finalize may have been armed while this write was
              // in flight; the now-live session supersedes it.
              _disarmPauseFinalize();
              if (_requireHeadBoundary) _armHeadBoundaryTimer(epoch);
              // The slices that raced the open belong to this file's first
              // burst; write them before publishing the live state.
              _replayPendingSlices(fileId, epoch: attemptEpoch);
              _log('requested realtime file=$fileId offset=$startOffset');
              _emit(
                _state.copyWith(
                  active: true,
                  fileId: fileId,
                  path: _path,
                  bytesReceived: _received,
                  message: AppL10n.current.realtimeTransferring,
                  clearMessageKey: true,
                  sequenceGaps: _sequenceGaps,
                  resumedSession: _resumedSession,
                  integritySuspect: _integritySuspect,
                  identityUnproven: _identityUnproven,
                  takeToken: _currentTakeToken,
                  quarantinedPath: _quarantinedPath,
                  clearFinalizeReason: true,
                  clearTakeToken: _currentTakeToken == null,
                  clearQuarantinedPath: _quarantinedPath == null,
                ),
              );
            } else {
              // stop()/dispose() (or a newer start) detached the sink while
              // the start command was in flight; do not resurrect it.
              _log('start for $fileId superseded before it went live');
            }
          }
        }
      }
    } catch (e, st) {
      final abandonedByOwnership =
          e is _StartAbandoned ||
          (openedSink != null &&
              !_startStillOurs(
                fileId: fileId,
                sink: openedSink,
                epoch: openedEpoch,
                stopRequests: stopRequests,
              ));
      if (abandonedByOwnership) {
        // A guarded/cancelled write: the session it belonged to is already
        // gone (stop/switch) or a newer start owns the sink now. Close only
        // this attempt's sink; never finalize whatever replaced it.
        _log('start for $fileId abandoned before it went live: $e');
        if (openedSink != null) {
          await _abandonOpenSink(openedSink, fileId, openedEpoch);
        }
      } else {
        failure = e;
        failureStack = st;
        _log('start for $fileId failed: $e');
        if (_pendingStartFileId == null) {
          // No newer file waiting: close whatever this attempt opened so no
          // half-open sink is left behind, and report why it ended.
          //
          // A finalize may already be closing the previous sink (stop/pause
          // raced this start). Its generation was bumped by this open, so its
          // tail will not publish state; wait for it, then finalize the sink
          // that belongs to this failed attempt.
          final closing = _finalizeInFlight;
          if (closing != null) await closing;
          await _finalize(
            keepActive: false,
            reason: 'start_failed',
            emptyMessage: AppL10n.current.realtimeStartFailed,
          );
        }
      }
    } finally {
      _starting = false;
      _startingFileId = null;
      _startingEpoch = null;
      _startingTakeToken = null;
      _startingRxSeq = null;
      _startingStopRequests = null;
    }

    if (_pendingStartFileId != null) {
      // Only a real deferred request pays for the handoff. A plain start must
      // complete without an extra suspension: listeners that observe the live
      // edge (and the deferred start bound to it) rely on the ordering this
      // function had before the handoff helper was extracted.
      await _drainPendingStart();
      return;
    }
    if (failure != null) {
      Error.throwWithStackTrace(failure, failureStack ?? StackTrace.current);
    }
  }

  /// Take identity of the file currently open, if any.
  int? get _currentTakeToken =>
      _fileId == null ? null : _fileTakeTokens[_fileId];

  /// Open the append sink for [fileId] under an explicit [mode].
  ///
  /// `fresh` never appends: it moves every same-id export (canonical `.opus`,
  /// `.wav`, `.ogg`, `.opus.bin`, `.opus.incomplete`/`.part`, labelled
  /// variants) plus the recorded file key into `exports/.quarantine` first and
  /// opens an empty canonical file. `resume` appends only when [takeToken]
  /// matches the identity that opened the existing file; a mismatch is treated
  /// as fresh (fail closed). `legacy` keeps the historical append behavior.
  ///
  /// Returns `false` when a finalize for a newer state landed while the
  /// directory/file probes were awaiting; no sink is left open in that case.
  Future<bool> _openSession(
    int fileId, {
    required RealtimeStartMode mode,
    int? takeToken,
    bool identityUnproven = false,
  }) async {
    final epoch = _sessionEpoch;

    if (_fileId == fileId && _sink != null && _path != null) {
      return _sessionCompatible(fileId, mode, takeToken);
    }

    final dir = await _exportDir();
    if (epoch != _sessionEpoch) return false;
    final path = p.join(dir.path, '$fileId.opus');
    final file = File(path);
    final existedBefore = await file.exists();
    if (epoch != _sessionEpoch) return false;

    var effectiveMode = mode;
    if (effectiveMode == RealtimeStartMode.resume &&
        !(_fileTakeTokens.containsKey(fileId) &&
            _fileTakeTokens[fileId] == takeToken)) {
      // The pause/resume cannot prove it continues the same take; never append
      // another take's bytes to the old file.
      effectiveMode = RealtimeStartMode.fresh;
    }
    if (effectiveMode == RealtimeStartMode.resume) {
      final length = existedBefore ? await file.length() : 0;
      if (epoch != _sessionEpoch) return false;
      if (length == 0) effectiveMode = RealtimeStartMode.fresh;
    }

    var offset = 0;
    var decryptOn = false;
    var keyedRejected = false;
    var integritySuspect = false;
    String? quarantinedPath;
    int? quarantinedFileId;
    var freshMovedAny = false;
    if (effectiveMode == RealtimeStartMode.fresh) {
      // Preserve the previous take's key before the new take can overwrite it:
      // an encrypted quarantined `.opus` is useless without its material.
      final material = await _fileKeys.read('$fileId');
      if (epoch != _sessionEpoch) return false;
      final reusedBefore = _fileTakeTokens.containsKey(fileId);
      // Invalidate the previous take's derived artifacts *before* the scan.
      // Anything a conversion already produced is on disk by now, so the scan
      // below sees it; anything it produces later re-reads this epoch after its
      // last await and quarantines itself. Bumping after the scan would leave a
      // window where neither check can see the stale output.
      _freshOpenEpochs[fileId] = ++_freshOpenSeq;
      final quarantine = await _quarantineExportsForFreshTake(
        fileId: fileId,
        dir: dir,
        takeToken: takeToken,
        keyMaterial: material,
      );
      if (epoch != _sessionEpoch) return false;
      if (await file.exists()) {
        // The canonical name still exists (a directory, a failed move, or a
        // file re-created while we were quarantining): appending now would
        // splice the new take onto unknown bytes.
        throw BleError(
          BleFailureKind.quarantineFailed,
          AppL10n.current.realtimeQuarantineFailed(path),
        );
      }
      if (epoch != _sessionEpoch) return false;
      freshMovedAny = quarantine.movedAny;
      quarantinedPath =
          quarantine.canonicalPath ??
          (quarantine.movedAny || reusedBefore
              ? p.join(
                  quarantine.directoryPath,
                  quarantinedExportFileName(
                    '$fileId.opus',
                    takeToken,
                    quarantine.micros,
                  ),
                )
              : null);
      quarantinedFileId = quarantinedPath == null ? null : fileId;
      if (material != null) {
        // A fresh take has no identity for the old key. Leaving it in the store
        // would let a later plaintext resume restore a key that decrypts the
        // wrong bytes into noise.
        await _fileKeys.remove('$fileId');
        if (epoch != _sessionEpoch) return false;
      }
      await _fileKeys.clearEncrypted('$fileId');
      if (epoch != _sessionEpoch) return false;
      offset = 0;
    } else {
      quarantinedPath = null;
      quarantinedFileId = null;
      offset = existedBefore ? await file.length() : 0;
      if (epoch != _sessionEpoch) return false;
      // A paused/resumed transfer keeps the same file ID but the device does
      // not send another 1A07 head. Restore the unwrapped file key, otherwise
      // the appended slices stay ciphertext and decode into loud noise.
      decryptOn = crypto.hasFileDecryptor('$fileId');
      if (!decryptOn && offset > 0) {
        final material = await _fileKeys.read('$fileId');
        if (epoch != _sessionEpoch) return false;
        if (material != null) {
          decryptOn = crypto.restoreFileDecryptor(
            fileId: '$fileId',
            material: material,
          );
          _log('restored file key for $fileId decrypt=$decryptOn');
          if (!decryptOn) {
            // Persisted key material exists but cannot be restored: this
            // session must not silently fall back to 0xbc plaintext slices.
            keyedRejected = true;
            integritySuspect = true;
            _log('persisted file key for $fileId failed to restore (suspect)');
          }
        } else {
          final knownEncrypted =
              _encryptedFileIds.contains(fileId) ||
              await _fileKeys.isKnownEncrypted('$fileId');
          if (epoch != _sessionEpoch) return false;
          if (knownEncrypted) {
            // This file previously used encryption, but its key is missing:
            // fail closed so ~1/256 ciphertext slices starting with 0xbc never
            // leak into `.opus` or `PcmTap`.
            keyedRejected = true;
            integritySuspect = true;
            _log('missing file key for encrypted $fileId on resume (suspect)');
          }
        }
      }
    }

    // Last check before the sink exists: an aborted start (stop/cancel) must
    // not leave an open file or stale quarantine metadata behind.
    if (epoch != _sessionEpoch) return false;

    if (effectiveMode == RealtimeStartMode.fresh) {
      crypto.clearFile('$fileId');
      _encryptedFileIds.remove(fileId);
      _undecryptableLogged = false;
      _seenSeqHashes.clear();
      _seenSeqOrder.clear();
      _expectedSeq = 0;
      _sequenceGaps = 0;
      _unresolvedDroppedSeqs.clear();
      _acceptedAnySliceThisSession = false;
      _keyedHeadRejected = false;
      _dedupFileId = null;
      _log(
        'fresh open $path (quarantined=${quarantinedPath ?? "-"} '
        'moved=$freshMovedAny)',
      );
    } else if (decryptOn) {
      _encryptedFileIds.add(fileId);
    }

    // `openWrite` starts its open asynchronously; create the file here so a
    // caller inspecting the path right after start never races the open. An
    // unopenable path keeps surfacing through the sink's `done` error.
    try {
      file.createSync();
    } on FileSystemException {
      // The async sink open reports the failure on `done`.
    }
    _clearStaleAnnouncement();
    _sink = file.openWrite(mode: FileMode.append);
    _path = path;
    _fileId = fileId;
    _received = offset;
    _decryptOn = decryptOn;
    _keyedHeadRejected = keyedRejected;
    if (integritySuspect) _integritySuspect = true;
    _quarantinedPath = quarantinedPath;
    _quarantinedFileId = quarantinedFileId;
    _undecryptableLogged = false;
    _transportOwned = false;
    _freshTake = effectiveMode == RealtimeStartMode.fresh;
    _identityUnproven = identityUnproven;
    // Slice identity/sequence tracking is per file, but a pause/resume of the
    // same file must keep it: the device may retransmit slices that were
    // already written before the pause, and forgetting their hashes would
    // append them a second time. Only a different file/fresh take starts over.
    final keepSliceWindow =
        effectiveMode != RealtimeStartMode.fresh &&
        offset > 0 &&
        _dedupFileId == fileId;
    if (!keepSliceWindow) {
      _seenSeqHashes.clear();
      _seenSeqOrder.clear();
      _unresolvedDroppedSeqs.clear();
      _acceptedAnySliceThisSession = false;
      _sequenceGaps = 0;
      if (effectiveMode == RealtimeStartMode.legacy && offset > 0) {
        // Legacy direct append keeps its historical unanchored baseline.
        _expectedSeq = null;
      } else {
        _expectedSeq = offset > 0 ? offset ~/ 160 : 0;
      }
    } else {
      _acceptedAnySliceThisSession = false;
      // Same-file pause/resume keeps the previous session's sequence anchor.
      // The expected value is the last accepted seq + 1 (which also accounts
      // for gaps in the middle), not merely offset / 160. Only an unanchored
      // non-legacy resume falls back to the local offset.
      if (_expectedSeq == null && effectiveMode != RealtimeStartMode.legacy) {
        _expectedSeq = offset > 0 ? offset ~/ 160 : 0;
      }
    }
    if (effectiveMode == RealtimeStartMode.resume &&
        offset > 0 &&
        offset % 160 != 0) {
      _integritySuspect = true;
      _log('resume offset $offset is not frame aligned (suspect)');
    }
    _dedupFileId = fileId;
    // Appending to an export that already has bytes means the transfer was
    // paused/resumed (or relaunched), so the local copy is not a whole take.
    _resumedSession = effectiveMode != RealtimeStartMode.fresh && offset > 0;
    // Remember which take owns this canonical file. A later resume can only
    // append when it presents the same identity.
    _fileTakeTokens[fileId] = takeToken;
    // Invalidate the tail of any finalize that is still closing an older sink.
    _sessionEpoch++;
    // Report the decision synchronously: the owner uses it to reset decoder
    // state before the first frame of a new recording can reach it.
    onSessionOpened?.call(
      _resumedSession
          ? RealtimeSessionStart.continuation
          : RealtimeSessionStart.fresh,
    );
    // `add` never throws: a failed async open (missing directory) or a
    // disk-full write surfaces on `done`. Watch it once per opened sink — a
    // resume that keeps this same sink must not attach a second listener.
    // Only the session that opened this sink may record the failure, so the
    // guard uses the epoch this open just installed (the bump above): guarding
    // on the pre-bump epoch could never match, because no microtask runs
    // between the attach and the bump.
    final sink = _sink!;
    final sinkEpoch = _sessionEpoch;
    unawaited(
      sink.done.then(
        (_) {},
        onError: (Object e) {
          if (identical(_sink, sink) && _sessionEpoch == sinkEpoch) {
            _writeFailed = true;
          }
          _log('sink error: $e');
        },
      ),
    );
    _log(
      'open $path mode=${effectiveMode.name} offset=$offset '
      'decrypt=$_decryptOn resumed=$_resumedSession',
    );
    return true;
  }

  // ── Packet handling ─────────────────────────────────────────────────

  void _onPacket(DecodedPacket pkt) {
    if (pkt.cmdType != RxCmd.transportType &&
        pkt.cmdType != RxCmd.transportTypeAlt) {
      return;
    }
    final rxSeq = _stampRxSeq(pkt);

    // 1A06 — new file / transport status while recording.
    //
    // This frame only announces a candidate; it must never start a session
    // (the controller owns that decision). During a takeover it is ignored:
    // the device may still be draining the old transport, and the fresh
    // 1A/07 head is the only proof that the new file is on the wire.
    if (pkt.cmdId == RxCmd.recordStatusId && pkt.payload.length >= 4) {
      final newId = readU32Le(pkt.payload, 0);
      if (newId <= 0) return;
      if (_takeoverDepth > 0 ||
          _pendingTakeoverBarrier != null ||
          _requireHeadBoundary) {
        _log('1A06 file=$newId ignored during transport takeover');
        return;
      }
      if (_announcedFileId != newId) {
        _log('1A06 announced file=$newId (no auto-start)');
      }
      _announcedFileId = newId;
      _announcedRxSeq = rxSeq;
      return;
    }

    if (pkt.cmdId == RxCmd.fileSliceId || pkt.cmdId == RxCmd.fileSliceMarkId) {
      _onSlice(pkt, rxSeq);
      return;
    }

    if (_fileId == null || _sink == null) return;

    if (pkt.cmdId == RxCmd.fileHeadId) {
      _onHead(pkt, rxSeq);
      return;
    }

    if (pkt.cmdId == RxCmd.fileDoneId) {
      _onDone();
      return;
    }
  }

  void _onHead(DecodedPacket pkt, int rxSeq) {
    // A head received before a fresh take's start request is the previous
    // take's tail. Using it would install the wrong file key (or clear a head
    // barrier) for bytes that are not this take's.
    if (_freshTake && rxSeq <= _startWriteRxSeq) {
      _log('head predates the fresh take; ignored');
      return;
    }
    if (pkt.isRejected) {
      _log('device rejected realtime request for $_fileId');
      unawaited(
        _finalize(
          keepActive: false,
          reason: 'rejected',
          emptyMessage: AppL10n.current.realtimeRequestRejected,
        ),
      );
      return;
    }

    final secret = AudioFileSecretKey.parseFrame(pkt.raw);
    if (secret != null) {
      if (secret.fileId != _fileId) {
        // A recording can be active while a stale head for another file is
        // still in flight; its key must not be used for this stream.
        _log('head id=${secret.fileId} does not match $_fileId');
        return;
      }
      if (_requireHeadBoundary && rxSeq <= _startWriteRxSeq) {
        _log('head id=${secret.fileId} predates this start; ignored');
        return;
      }
      _encryptedFileIds.add(secret.fileId);
      _decryptOn = crypto.initFileDecrypt(
        fileId: '$_fileId',
        encryptedFileKey: secret.encryptedFileKey,
        sessionNonce: secret.sessionNonce,
        nonce: secret.nonce,
      );
      _log('head id=${secret.fileId} decrypt=$_decryptOn');
      if (!_decryptOn) {
        // A keyed head that cannot be unwrapped is a hard failure: fail closed
        // instead of letting ciphertext pass the 0xbc plaintext heuristic or
        // degrading a takeover barrier to a plaintext fallback.
        _keyedHeadRejected = true;
        _integritySuspect = true;
        _fileKeyWrite = _fileKeys.markEncrypted('$_fileId');
        unawaited(_fileKeyWrite);
        _log('keyed head id=${secret.fileId} rejected (fail-closed)');
        if (_state.active) {
          _emit(_state.copyWith(integritySuspect: true));
        }
        return;
      }
      _keyedHeadRejected = false;
      final material = crypto.exportFileKey('$_fileId');
      if (material != null) {
        _fileKeyWrite = Future.wait<void>(<Future<void>>[
          _fileKeys.write('$_fileId', material),
          _fileKeys.markEncrypted('$_fileId'),
        ]).then((_) {});
        unawaited(_fileKeyWrite);
      } else {
        _fileKeyWrite = _fileKeys.markEncrypted('$_fileId');
        unawaited(_fileKeyWrite);
      }
      _clearHeadBoundary('keyed head id=${secret.fileId}');
      return;
    }

    // A short (no-key) head is still a transport boundary. It carries the
    // file id at the same offset as the keyed head; a head for another file
    // cannot clear this session's barrier.
    int? shortId;
    if (pkt.raw.length >= 13) {
      shortId = readU32Le(pkt.raw, 9);
    } else if (pkt.payload.length >= 4) {
      // Tests/fakes may only supply the decoded payload.
      shortId = readU32Le(pkt.payload, 0);
    }
    if (shortId != null && shortId != _fileId) {
      _log('short head id=$shortId does not match $_fileId');
      return;
    }
    if (_requireHeadBoundary && rxSeq <= _startWriteRxSeq) {
      // Same boundary as the keyed path: a short head received before this
      // start's `1A/07` went out is the previous take's tail and cannot admit
      // slices into the new session.
      _log('short head id=${shortId ?? _fileId} predates this start; ignored');
      return;
    }
    _log('short head id=${shortId ?? _fileId} (no key)');
    _clearHeadBoundary('short head');
  }

  int _writeSlices(Uint8List frame) {
    final sink = _sink;
    final fileId = _fileId;
    if (sink == null || fileId == null) return 0;
    if (_keyedHeadRejected) {
      // A failed keyed head makes the session fail-closed: never fall through
      // to the 0xbc plaintext heuristic and never hand ciphertext to Opus.
      _integritySuspect = true;
      if (!_undecryptableLogged) {
        _undecryptableLogged = true;
        _log('drop slices after a rejected keyed 1A07 head');
      }
      return 0;
    }
    if (_requireHeadBoundary) {
      _integritySuspect = true;
      return 0;
    }
    var written = 0;
    var i = 9;
    while (frame.length - i >= 165) {
      final seq = readU32Le(frame, i);
      i += 4;
      i += 1; // flags
      final dataEnd = i + 160;
      if (dataEnd > frame.length) break;
      var chunk = Uint8List.sublistView(frame, i, dataEnd);
      i = dataEnd;
      if (i < frame.length) i += 1;

      if (_decryptOn) {
        final plain = crypto.decryptChunk(
          fileId: '$fileId',
          sequence: seq,
          data: chunk,
        );
        if (plain == null || plain.isEmpty) {
          _noteDroppedSlice(seq);
          if (!_undecryptableLogged) {
            _undecryptableLogged = true;
            _log('drop slice without a usable file decryptor');
          }
          continue;
        }
        chunk = plain;
      } else if (chunk.isEmpty || chunk[0] != 0xbc) {
        // No 1A07 head/key yet. Never append ciphertext to the .opus file or
        // hand it to Opus: random bytes decode into full-scale noise.
        _noteDroppedSlice(seq);
        if (!_undecryptableLogged) {
          _undecryptableLogged = true;
          _log('drop undecryptable slice (waiting for file key)');
        }
        continue;
      }

      // A slice older than the whole dedup window is a retransmit whose hash
      // was evicted. Appending it now would splice old audio onto the end of
      // the file and break continuity, so drop it without touching counters.
      final newestSeq = _seenSeqOrder.isEmpty ? null : _seenSeqOrder.last;
      if (newestSeq != null && seq <= newestSeq - seenSeqWindow) {
        _log('drop late slice seq=$seq behind window (newest=$newestSeq)');
        continue;
      }

      // Duplicate detection happens *after* decryption/plaintext validation:
      // two different payloads claiming the same sequence cannot be resolved
      // locally, so the first copy is kept and the take becomes suspect.
      final hash = _chunkHash(chunk);
      final previous = _seenSeqHashes[seq];
      if (previous != null) {
        if (previous == hash) {
          // BLE retransmit: append once.
          continue;
        }
        _integritySuspect = true;
        _log('conflicting duplicate seq=$seq; first copy kept (suspect)');
        continue;
      }
      if (!_checkSequenceForWrite(seq)) continue;
      _seenSeqHashes[seq] = hash;
      _seenSeqOrder.addLast(seq);
      while (_seenSeqOrder.length > seenSeqWindow) {
        final oldest = _seenSeqOrder.removeFirst();
        _seenSeqHashes.remove(oldest);
      }
      sink.add(chunk);
      written += chunk.length;
      _noteSliceSequence(seq);
      onDecryptedFrame?.call(chunk);
    }
    return written;
  }

  /// One `1A/08` frame carries one or more `[seq][flags][160 B]` chunks; the
  /// replay writes exactly those bytes, so this is the count the state shows.
  static int _payloadBytesOf(Uint8List frame) {
    var bytes = 0;
    var i = 9;
    while (frame.length - i >= 165) {
      i += 5; // sequence (4) + flags (1)
      if (i + 160 > frame.length) break;
      bytes += 160;
      i += 160;
      if (i < frame.length) i += 1;
    }
    return bytes;
  }

  /// Re-arm the live transfer after a short pause without reopening the sink.
  ///
  /// Returns `false` (and sends nothing) when a start is already in flight,
  /// when the session already finalized (long pause — the caller must let the
  /// file list decide the current file), or when this stream has no file key.
  /// There is deliberately no second packet path and no new key here: the same
  /// file id, offset and decryptor continue.
  ///
  /// The idle-finalize timer is only cancelled once the re-arm is actually
  /// attempted. A `false` return must leave the pause timer alone: without a
  /// file key there is nothing to re-arm, and the 2 s finalize → `listFiles` →
  /// `startForFile` path is the only way the stream can recover. Cancelling it
  /// up front left the session "active" forever with no slices and no timer.
  Future<bool> resumeCurrentFile() async {
    if (_starting) return false;
    final fileId = _fileId;
    if (fileId == null || _sink == null) return false;
    if (!_decryptOn || !crypto.hasFileDecryptor('$fileId')) return false;

    _starting = true; // serialise with startForFileWithMode
    final sinkAtAttempt = _sink;
    final epoch = _sessionEpoch;
    final stopRequests = _stopRequests;
    final attemptEpoch = ++_startEpoch;
    _startingEpoch = attemptEpoch;
    _startingFileId = fileId;
    _startingTakeToken = _fileTakeTokens[fileId];
    _startingRxSeq = _lastRxSeq;
    _startingStopRequests = _stopRequests;
    _clearAnnouncement();
    _disarmPauseFinalize();
    try {
      await _writeStartFrame(
        DeviceCommands.startTransportAudioFile(
          fileId: fileId,
          alreadyTransferred: _received,
          realtimeFlag: 1,
        ),
        () =>
            stopRequests == _stopRequests &&
            _sessionEpoch == epoch &&
            _sink != null &&
            identical(_sink, sinkAtAttempt) &&
            _fileId == fileId,
      );
      if (_fileId != fileId ||
          !identical(_sink, sinkAtAttempt) ||
          _sessionEpoch != epoch ||
          stopRequests != _stopRequests) {
        // A finalize (stop/pause) landed while the re-arm was in flight; the
        // session this call belonged to is gone. Do not publish it as active.
        _log('resume re-arm superseded before it completed');
        return false;
      }
      _transportOwned = true;
      // A pause status may have been reported while the re-arm write was in
      // flight; the successful re-arm wins over that claim.
      _disarmPauseFinalize();
      _replayPendingSlices(fileId, epoch: attemptEpoch);
      _emit(
        _state.copyWith(
          active: true,
          fileId: fileId,
          path: _path,
          bytesReceived: _received,
          message: AppL10n.current.realtimeTransferring,
          clearMessageKey: true,
          sequenceGaps: _sequenceGaps,
          resumedSession: _resumedSession,
          integritySuspect: _integritySuspect,
          identityUnproven: _identityUnproven,
          takeToken: _currentTakeToken,
          quarantinedPath: _quarantinedPath,
          clearFinalizeReason: true,
          clearTakeToken: _currentTakeToken == null,
          clearQuarantinedPath: _quarantinedPath == null,
        ),
      );
      return true;
    } on _StartAbandoned {
      _log('resume re-arm abandoned before it was written');
      return false;
    } catch (e) {
      _log('resume re-arm failed: $e');
      // The write failed, so no new slices are guaranteed. Re-arm the pause
      // settle timer (as paused, not stopped) instead of leaving a live-looking
      // session with no timer.
      onRecordingStopped(paused: true);
      return false;
    } finally {
      _starting = false;
      if (_startingEpoch == attemptEpoch) {
        _startingFileId = null;
        _startingEpoch = null;
        _startingTakeToken = null;
        _startingRxSeq = null;
        _startingStopRequests = null;
      }
      try {
        await _drainPendingStart();
      } catch (e) {
        _log('pending start after resume failed: $e');
      }
    }
  }

  /// Call when recording pauses/stops — finalize after a short idle settle.
  ///
  /// [paused] distinguishes a device-confirmed pause (`0x18/82` status 2) from
  /// a real stop/status-0 (or a recovery failure): both finalize the same
  /// file after the settle, but only a pause may be resumed, so the journal
  /// must not record it as a superseded take. A real stop still arrives with
  /// its own status-0 terminal write, which outranks the pause phase.
  ///
  /// The timer is bound to the session generation, file id and an arm token.
  /// Any successful re-arm (slice arrival, [resumeCurrentFile] or
  /// [startForFile]) advances the token, so a timer armed during a start that
  /// later goes live cannot end that take.
  void onRecordingStopped({bool paused = false}) {
    if (!_state.active && _sink == null) return;
    final epoch = _sessionEpoch;
    final fileId = _fileId;
    final token = ++_pauseArmToken;
    final reason = paused ? 'recording_paused' : 'recording_stopped';
    _idleFinalizeTimer?.cancel();
    _idleFinalizeTimer = Timer(const Duration(seconds: 2), () {
      if (token != _pauseArmToken ||
          epoch != _sessionEpoch ||
          fileId != _fileId) {
        _log('pause settle ignored (session moved on)');
        return;
      }
      _idleFinalizeTimer = null;
      unawaited(_finalize(keepActive: false, reason: reason));
    });
  }

  /// Immediately finalizes a paused session with `reason: 'recording_paused'`
  /// and cancels the 2 s settle timer.
  ///
  /// Callers whose [resumeCurrentFile] returned `false` call this before
  /// reopening via `listFiles` + `startForFile`, avoiding a 2 s delayed timer
  /// firing into the resumed take.
  Future<void> finalizeForResume() async {
    _disarmPauseFinalize();
    if (!_state.active && _sink == null) return;
    await _finalize(keepActive: false, reason: 'recording_paused');
  }

  Future<String?> stop() {
    _stopRequests++;
    _clearAnnouncement();
    _pendingTakeoverBarrier = null;
    _takeoverDepth = 0;
    _takeoverTokens.clear();
    _pendingStartMode = null;
    _pendingStartTakeToken = null;
    _pendingStartTakeoverToken = null;
    _pendingStartIdentityUnproven = false;
    return _finalize(keepActive: false, reason: 'stop');
  }

  Future<void> dispose() async {
    _progressThrottle.reset();
    _idleFinalizeTimer?.cancel();
    await stop();
    await _sub?.cancel();
    _sub = null;
    _progressThrottle.dispose();
    await _stateController.close();
  }
}
