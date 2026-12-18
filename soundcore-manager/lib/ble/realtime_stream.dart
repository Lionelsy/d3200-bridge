import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../crypto/device_crypto.dart';
import '../platform/app_paths.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../state/export_catalog.dart';
import 'emit_throttle.dart';

/// A transport write that can be abandoned while it sits in a write queue.
///
/// The shared wire arbiter calls [stillValid] immediately before it puts the
/// frame on the wire. A false result must cancel the write with
/// `WireWriteCancelled` instead of writing a stale `1A/07`. This typedef
/// mirrors the arbiter's `GuardedWrite`; it is declared here so this file does
/// not depend on the arbiter implementation.
typedef RealtimeGuardedWrite = Future<void> Function(
  List<int> frame,
  bool Function() stillValid,
);

/// How a live export file is opened for [RealtimeBleStream.startForFileWithMode].
///
/// The mode is the authority on append-vs-fresh; [takeToken] only proves which
/// take owns an existing file.
enum RealtimeStartMode {
  /// A new take. Any existing `<fileId>.opus` (and its same-id sidecars) is
  /// moved to `exports/.quarantine` before the sink opens, so a reused file id
  /// can never append the new take's bytes to the old take's audio.
  fresh,

  /// The same take continues (pause/long-pause/explicit resume). When the
  /// recorded take token matches, the canonical file is appended to.
  resume,

  /// Pre-token API behavior: append when the file already has bytes. Only
  /// direct/legacy callers and tests use this; production starts pass a mode.
  legacy,
}

/// Live status of Feishu-style realtime BLE transfer (`1A07` realtimeFlag=1).
class RealtimeStreamState {
  /// Prefix of the per-slice progress message (`实时接收 N KB`).
  ///
  /// The byte counter changes every slice, so listeners must compare
  /// [messageKey] instead of [message] when deciding whether the *meaning* of
  /// the state changed.
  static const String receivingMessagePrefix = '实时接收 ';

  /// [messageKey] shared by every [receivingMessagePrefix] progress message.
  static const String progressMessageKey = 'realtime-progress';

  /// [finalizeReason] of a live session that was replaced by a new take for the
  /// same device file id before it published its file.
  ///
  /// Such a final carries no [path]: the previous take's bytes were either
  /// quarantined already or belong to the old take and must never be
  /// registered/converted as the new take's result.
  static const String takeSupersededFinalizeReason = 'take_superseded';

  const RealtimeStreamState({
    this.active = false,
    this.fileId,
    this.path,
    this.bytesReceived = 0,
    this.message = '',
    this.finalizeReason,
    this.sequenceGaps = 0,
    this.resumedSession = false,
    this.integritySuspect = false,
    this.identityUnproven = false,
    this.takeToken,
    this.quarantinedPath,
  });

  final bool active;
  final int? fileId;
  final String? path;
  final int bytesReceived;
  final String message;

  /// Why the live session ended: `stop`, `switch`, `rejected`, `done`,
  /// `recording_stopped` (a generic stop/recovery final), `recording_paused`
  /// (a device-confirmed pause settle), `start_failed` or
  /// [takeSupersededFinalizeReason]. Null while a session is streaming.
  ///
  /// `recording_paused` is the only non-`done` final that still belongs to a
  /// resumable take; `recording_stopped` keeps its historical terminal
  /// meaning for device/background tokens. Only `done` (1A0A) means the
  /// device finished the file on its own; the other reasons must never be
  /// treated as a complete take.
  final String? finalizeReason;

  /// Number of slice sequence numbers that did not follow the previous one
  /// (missing and out-of-order slices count; duplicates are dropped and do
  /// not add a gap). 0 means the exported bytes were written contiguously.
  final int sequenceGaps;

  /// True when this session appended to an export file that already held
  /// bytes, i.e. a resumed/paused transfer rather than a fresh file.
  final bool resumedSession;

  /// True when the bytes in this session cannot be proven to be one
  /// contiguous take: a transport takeover was involved, a slice arrived
  /// before the `1A/07` head boundary, or two different payloads claimed the
  /// same sequence number.
  ///
  /// A suspect export is renamed to `<file>.opus.incomplete` on finalize and
  /// is never published as [path]. It must not be registered as a complete
  /// recording nor used as proof that a device file was copied locally.
  final bool integritySuspect;

  /// True when the take identity could not be proven (a previous same-id
  /// export exists, the journal was missing/rejected, or the device clock or
  /// transport evidence did not match). Deliberately separate from
  /// [integritySuspect]: the local bytes may be contiguous, but they must never
  /// be published as a complete take or used as delete proof.
  ///
  /// For a device take `false` only means its own fresh/live boundary was
  /// proven; it never means App ownership, delete eligibility or a
  /// cross-process resume.
  final bool identityUnproven;

  /// Identity of the controller take that owns this stream session.
  ///
  /// Set from the open mode (fresh/resume) and carried on every state the
  /// session emits, including finals. The controller compares it with its
  /// current take token so a late final from a superseded take can never bind
  /// a delete candidate to, or clear, the new take. Null means the identity is
  /// unknown (legacy/direct starts, device-key sessions).
  final int? takeToken;

  /// Where a previous take's local artifact for the same file id was moved
  /// when this session opened [RealtimeStartMode.fresh].
  ///
  /// Non-null means the file id was reused: the controller must retire the
  /// previous take's delete intent and local sidecars before treating the
  /// session as the new take's local copy. It may name the quarantine target
  /// even when only sidecars existed, so it is a reuse signal, not a promise
  /// that the exact path exists.
  final String? quarantinedPath;

  /// Semantic identity of [message].
  ///
  /// Every `实时接收 N KB` progress text maps to [progressMessageKey]; all
  /// other messages keep their own text. Compare this key (plus
  /// [bytesReceived]) to detect a meaningful message change without treating
  /// a 50 Hz byte counter as a state edge.
  String get messageKey =>
      message.startsWith(receivingMessagePrefix) ? progressMessageKey : message;

  RealtimeStreamState copyWith({
    bool? active,
    int? fileId,
    String? path,
    int? bytesReceived,
    String? message,
    String? finalizeReason,
    int? sequenceGaps,
    bool? resumedSession,
    bool? integritySuspect,
    bool? identityUnproven,
    int? takeToken,
    String? quarantinedPath,
    bool clearFile = false,
    bool clearFinalizeReason = false,
    bool clearTakeToken = false,
    bool clearQuarantinedPath = false,
  }) {
    return RealtimeStreamState(
      active: active ?? this.active,
      fileId: clearFile ? null : (fileId ?? this.fileId),
      path: clearFile ? null : (path ?? this.path),
      bytesReceived: bytesReceived ?? this.bytesReceived,
      message: message ?? this.message,
      finalizeReason: clearFinalizeReason
          ? null
          : (finalizeReason ?? this.finalizeReason),
      sequenceGaps: sequenceGaps ?? this.sequenceGaps,
      resumedSession: resumedSession ?? this.resumedSession,
      integritySuspect: integritySuspect ?? this.integritySuspect,
      identityUnproven: identityUnproven ?? this.identityUnproven,
      takeToken: clearFile || clearTakeToken
          ? null
          : (takeToken ?? this.takeToken),
      quarantinedPath: clearFile || clearQuarantinedPath
          ? null
          : (quarantinedPath ?? this.quarantinedPath),
    );
  }
}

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
              message:
                  '${RealtimeStreamState.receivingMessagePrefix}${(_received / 1024).toStringAsFixed(1)} KB',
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
                  message: '实时传输中…',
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
            emptyMessage: '实时传输启动失败',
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

  /// Hands a deferred start request to [startForFileWithMode] after the
  /// in-flight attempt (or resume re-arm) settled.
  ///
  /// Returns whether a pending request was drained. When one was, the newer
  /// file owns the session and a failure of the older attempt is not reported:
  /// the handoff already replaced it.
  Future<bool> _drainPendingStart() async {
    final next = _pendingStartFileId;
    if (next == null) return false;
    final nextToken = _pendingStartTakeoverToken;
    final nextMode = _pendingStartMode ?? RealtimeStartMode.legacy;
    final nextTakeToken = _pendingStartTakeToken;
    final nextIdentityUnproven = _pendingStartIdentityUnproven;
    _pendingStartFileId = null;
    _pendingStartMode = null;
    _pendingStartTakeToken = null;
    _pendingStartTakeoverToken = null;
    _pendingStartIdentityUnproven = false;
    await startForFileWithMode(
      next,
      mode: nextMode,
      takeToken: nextTakeToken,
      takeoverToken: nextToken,
      identityUnproven: nextIdentityUnproven,
    );
    return true;
  }

  /// Whether [mode]/[takeToken] may continue the session that currently owns
  /// [fileId].
  ///
  /// Legacy always may (historical append semantics). Resume may only when the
  /// stream recorded an identity for this file *and* it equals the caller's.
  /// A missing key is never a match — the old `null == null` comparison let a
  /// cold process append to a file it had never opened. Fresh never may: it
  /// always quarantines and starts at offset 0.
  bool _sessionCompatible(int fileId, RealtimeStartMode mode, int? takeToken) {
    switch (mode) {
      case RealtimeStartMode.legacy:
        return true;
      case RealtimeStartMode.fresh:
        return false;
      case RealtimeStartMode.resume:
        return _fileTakeTokens.containsKey(fileId) &&
            _fileTakeTokens[fileId] == takeToken;
    }
  }

  /// Take identity of the file currently open, if any.
  int? get _currentTakeToken =>
      _fileId == null ? null : _fileTakeTokens[_fileId];

  /// True while [fileId]'s freshly opened sink is still the live session and
  /// no stop/newer start has invalidated this attempt.
  bool _startStillOurs({
    required int fileId,
    required IOSink? sink,
    required int? epoch,
    required int stopRequests,
  }) {
    return sink != null &&
        stopRequests == _stopRequests &&
        _sessionEpoch == epoch &&
        _sink != null &&
        identical(_sink, sink) &&
        _fileId == fileId;
  }

  /// Write a `1A/07` start, letting a queued guarded write cancel itself.
  Future<void> _writeStartFrame(List<int> frame, bool Function() stillValid) {
    final guarded = writeGuarded;
    if (guarded != null) return guarded(frame, stillValid);
    if (!stillValid()) throw const _StartAbandoned();
    return write(frame);
  }

  /// Detach and close a sink opened by an attempt that never went live.
  ///
  /// Only closes the sink while this attempt still owns it; a finalize or a
  /// newer start that already detached it is left alone.
  Future<void> _abandonOpenSink(IOSink sink, int fileId, int? epoch) async {
    if (!identical(_sink, sink) ||
        _sessionEpoch != epoch ||
        _fileId != fileId) {
      return;
    }
    final path = _path;
    _sink = null;
    _path = null;
    _fileId = null;
    _received = 0;
    _transportOwned = false;
    _requireHeadBoundary = false;
    _takeoverSession = false;
    _integritySuspect = false;
    _writeFailed = false;
    _identityUnproven = false;
    _freshTake = false;
    _keyedHeadRejected = false;
    _expectedSeq = null;
    _acceptedAnySliceThisSession = false;
    _unresolvedDroppedSeqs.clear();
    _quarantinedPath = null;
    _quarantinedFileId = null;
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = null;
    // Invalidate any finalize tail that captured this sink, and remember the
    // generation that owns the empty-file cleanup below.
    final guardEpoch = ++_sessionEpoch;
    try {
      await sink.flush();
      await sink.close();
    } catch (_) {}
    if (path != null) await _deleteIfEmpty(path, epoch: guardEpoch);
  }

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
        throw StateError('无法隔离旧录音文件 $path');
      }
      _quarantinedPath =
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
      _quarantinedFileId = _quarantinedPath == null ? null : fileId;
      if (material != null) {
        // A fresh take has no identity for the old key. Leaving it in the store
        // would let a later plaintext resume restore a key that decrypts the
        // wrong bytes into noise.
        await _fileKeys.remove('$fileId');
        if (epoch != _sessionEpoch) return false;
      }
      crypto.clearFile('$fileId');
      offset = 0;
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
        'fresh open $path (quarantined=${_quarantinedPath ?? "-"} '
        'moved=${quarantine.movedAny})',
      );
    } else {
      _quarantinedPath = null;
      _quarantinedFileId = null;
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
            _integritySuspect = true;
            _log('persisted file key for $fileId failed to restore (suspect)');
          }
        }
      }
    }

    // Last check before the sink exists: an aborted start (stop/cancel) must
    // not leave an open file behind.
    if (epoch != _sessionEpoch) return false;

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

  /// Moves every local export of [fileId] into `exports/.quarantine`.
  ///
  /// The canonical `.opus` keeps its extension
  /// (`ID.quarantined-TOKEN-MICROS.opus`) and its key material is written next
  /// to it as `QUARANTINED.opus.key.json`. Any rename failure is rolled back
  /// and thrown so the start fails closed instead of appending to a partially
  /// quarantined state. The one exception is a sidecar that vanished between
  /// the directory scan and its rename (the WAV conversion's `.part`): there
  /// is nothing left to protect at that path, so it is skipped; a vanished
  /// canonical `.opus` is still caught by the caller's post-scan check.
  Future<
    ({String directoryPath, bool movedAny, String? canonicalPath, int micros})
  >
  _quarantineExportsForFreshTake({
    required int fileId,
    required Directory dir,
    required int? takeToken,
    required FileDecryptMaterial? keyMaterial,
  }) async {
    final quarantineDir = Directory(p.join(dir.path, '.quarantine'));
    await quarantineDir.create(recursive: true);
    final micros = DateTime.now().microsecondsSinceEpoch;
    final moved = <({File source, File target})>[];
    String? canonicalPath;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (ExportCatalog.fileIdFromPath(name) != fileId) continue;
        final target = File(
          p.join(
            quarantineDir.path,
            quarantinedExportFileName(name, takeToken, micros),
          ),
        );
        if (await target.exists()) {
          throw FileSystemException('隔离目标已存在', target.path);
        }
        final source = File(entity.path);
        try {
          await source.rename(target.path);
        } on FileSystemException {
          // A concurrent best-effort writer (the WAV conversion's
          // `.wav.part`) may remove its file between the scan and this
          // rename. Nothing remains at the source path, so skipping cannot
          // splice the new take onto old bytes; the caller re-checks the
          // canonical name after the scan. Any other rename failure still
          // rolls back and fails closed.
          if (await source.exists()) rethrow;
          _log('quarantine skipped vanished ${p.basename(source.path)}');
          continue;
        }
        moved.add((source: source, target: target));
        if (name == '$fileId.opus') canonicalPath = target.path;
      }
      if (canonicalPath != null && keyMaterial != null) {
        final keyFile = File('$canonicalPath.key.json');
        await keyFile.writeAsString(
          jsonEncode(<String, dynamic>{
            'fileId': fileId,
            'key': _bytesToHex(keyMaterial.key),
            'nonce': _bytesToHex(keyMaterial.nonce),
            'savedAt': DateTime.now().toIso8601String(),
          }),
          flush: true,
        );
      }
    } catch (e) {
      // Roll back so the caller can fail without losing the old take's bytes
      // from their canonical names.
      for (final entry in moved.reversed) {
        try {
          await entry.target.rename(entry.source.path);
        } catch (_) {
          _log(
            'quarantine rollback failed: ${entry.target.path} -> '
            '${entry.source.path}',
          );
        }
      }
      rethrow;
    }
    return (
      directoryPath: quarantineDir.path,
      movedAny: moved.isNotEmpty,
      canonicalPath: canonicalPath,
      micros: micros,
    );
  }

  // ── Packet handling ─────────────────────────────────────────────────

  /// Forget the current `1A06` announcement. Announcement state is scoped to
  /// one session and must not admit a previous take's tail into the next one.
  void _clearAnnouncement() {
    _announcedFileId = null;
    _announcedRxSeq = null;
  }

  /// Clear an announcement received at or before the current start request,
  /// keeping one received after the request (the new take's own burst).
  void _clearStaleAnnouncement() {
    if (_announcedFileId == null) return;
    final announcedRx = _announcedRxSeq;
    final startingRx = _startingRxSeq;
    if (startingRx == null || announcedRx == null || announcedRx <= startingRx) {
      _clearAnnouncement();
    }
  }

  int _stampRxSeq(DecodedPacket pkt) {
    final stamped = pkt.rxSeq;
    if (stamped != null) {
      if (stamped > _arrivalSeq) _arrivalSeq = stamped;
      _lastRxSeq = stamped;
      return stamped;
    }
    final seq = ++_arrivalSeq;
    _lastRxSeq = seq;
    return seq;
  }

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

  void _onSlice(DecodedPacket pkt, int rxSeq) {
    final owned = _fileId != null && _sink != null;
    if (!owned || !_transportOwned) {
      // The sink for the announced file may still be opening, or its 1A/07
      // start may not be on the wire yet. Only a slice with a provable owner
      // may be held for replay; a stale pull tail must be dropped here.
      if (_admitPendingSlice(rxSeq)) {
        final target = _pendingSliceTarget!;
        if (_pendingSlices.length < _maxPendingSlices) {
          _pendingSlices.add(
            _PendingSlice(
              target,
              pkt.raw,
              _pendingSliceStartEpoch,
              _pendingSliceTakeToken,
            ),
          );
          // The bytes are received but may not be written until this stream's
          // own `1A/07` proves the transport belongs to the session. Report
          // them as received anyway: a start that is still in flight must not
          // look like it lost the device's first burst.
          _publishPendingBytes(target);
        } else {
          _log('pending slice buffer full; dropping slice');
        }
      } else if (owned && _requireHeadBoundary) {
        // A slice before the head of a takeover-started session is stale
        // tail: it can never become part of a trusted export.
        _integritySuspect = true;
        _log('drop slice before the 1A07 head boundary');
      }
      return;
    }

    if (_requireHeadBoundary) {
      _integritySuspect = true;
      _log('drop slice before the 1A07 head boundary');
      return;
    }

    final n = _writeSlices(pkt.raw);
    if (n > 0) {
      _received += n;
      // A takeover-started session ignores its 1A0A (it may be the abandoned
      // pull's tail), so the stop/settle timer is its only finalize path. Tail
      // slices arriving after status 0 must therefore reset that timer instead
      // of cancelling it, or the session stays active forever.
      if (_takeoverSession && _idleFinalizeTimer != null) {
        onRecordingStopped();
      } else {
        _disarmPauseFinalize();
      }
      _publishReceiving();
    }
  }

  /// Decide whether a slice (which carries no file id) belongs to the file
  /// whose sink is being opened or whose `1A/07` start is in flight.
  bool _admitPendingSlice(int rxSeq) {
    _pendingSliceTarget = null;
    _pendingSliceStartEpoch = null;
    _pendingSliceTakeToken = null;
    final target = _startingFileId ?? _fileId;
    if (target == null) return false;
    final startingEpoch = _startingEpoch;
    if (startingEpoch == null || startingEpoch != _startEpoch) return false;
    // A stop that landed after the start request invalidates the admission
    // even while the aborted start is still awaiting its directory probe.
    if (_startingStopRequests != _stopRequests) return false;
    if (_takeoverDepth != 0 || _pendingTakeoverBarrier != null) return false;
    if (_requireHeadBoundary) return false;
    if (_pendingStartFileId != null && _pendingStartFileId == target) {
      return false;
    }
    // While a different file's sink is still open this burst belongs to the
    // old transport, not the announced one.
    if (_fileId != null && _fileId != target) return false;

    final announced = _announcedFileId;
    if (announced != null && announced != target) return false;
    if (announced == target) {
      final announcedRx = _announcedRxSeq;
      if (announcedRx != null && rxSeq <= announcedRx) return false;
    } else {
      // An explicit start without a fresh 1A06: only slices received after
      // the start request can belong to it.
      final startingRx = _startingRxSeq;
      if (startingRx != null && rxSeq <= startingRx) return false;
    }
    // A fresh take that reuses an id this process already streamed can race
    // the previous transport's tail. Until the device announces this exact id
    // *after* the start request, a slice in the opening window cannot be
    // attributed to the new take (the old tail and the new first burst look
    // identical). Drop it; the device retransmits or the new transport's own
    // post-open slices arrive immediately.
    if (_freshTake && _fileTakeTokens.containsKey(target)) {
      final announcedRx = _announcedRxSeq;
      final startingRx = _startingRxSeq;
      final postStartAnnouncement =
          announced == target &&
          announcedRx != null &&
          startingRx != null &&
          announcedRx > startingRx;
      if (!postStartAnnouncement) {
        _log('drop slice in fresh-reuse window (no post-start announcement)');
        return false;
      }
    }
    _pendingSliceTarget = target;
    _pendingSliceStartEpoch = startingEpoch;
    _pendingSliceTakeToken = _startingTakeToken ?? _fileTakeTokens[target];
    return true;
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
          emptyMessage: '设备拒绝了实时传输请求',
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
        _log('keyed head id=${secret.fileId} rejected (fail-closed)');
        if (_state.active) {
          _emit(_state.copyWith(integritySuspect: true));
        }
        return;
      }
      _keyedHeadRejected = false;
      final material = crypto.exportFileKey('$_fileId');
      if (material != null) {
        _fileKeyWrite = _fileKeys.write('$_fileId', material);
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

  void _clearHeadBoundary(String why) {
    if (!_requireHeadBoundary) return;
    _requireHeadBoundary = false;
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = null;
    _log('head boundary cleared ($why)');
    final fileId = _fileId;
    if (fileId != null && _transportOwned) {
      final replayed = _replayPendingSlices(fileId, epoch: _startingEpoch);
      if (replayed > 0) {
        _disarmPauseFinalize();
        _publishReceiving();
      }
    }
  }

  void _armHeadBoundaryTimer(int epoch) {
    if (!_requireHeadBoundary) return;
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = Timer(headBoundaryTimeout, () {
      _headBoundaryTimer = null;
      if (!_requireHeadBoundary || epoch != _sessionEpoch || _sink == null) {
        return;
      }
      _integritySuspect = true;
      if (!_decryptOn && !_keyedHeadRejected) {
        // Plaintext live mic: dropping forever would mean silence. Accept
        // 0xbc slices again, but never publish the take as complete.
        _requireHeadBoundary = false;
        _log(
          'no 1A07 head within $headBoundaryTimeout; '
          'plaintext fallback (suspect)',
        );
        final fileId = _fileId;
        if (fileId != null && _transportOwned) {
          final replayed = _replayPendingSlices(fileId, epoch: _startingEpoch);
          if (replayed > 0) {
            _disarmPauseFinalize();
            _publishReceiving();
          }
        }
      } else {
        // Keyed session without a fresh head: the key may be a restored one,
        // but the transport boundary is unproven. Keep dropping (the device
        // file remains the authoritative copy).
        _log(
          'no 1A07 head within $headBoundaryTimeout; '
          'keyed session keeps dropping slices',
        );
      }
    });
  }

  void _onDone() {
    if (_takeoverSession) {
      // A done frame carries no file id. In a takeover-started session it is
      // indistinguishable from the tail of the transport that was stopped and
      // drained, so it must never finalize the take. The controller's
      // stop/status path owns the finalize.
      _integritySuspect = true;
      _log('ignore 1A0A done for a takeover-started session');
      return;
    }
    // Only this stream's own, already written start command proves the
    // transport belongs to this session; without that (and without any
    // bytes) the frame may be the tail of an abandoned offline pull and must
    // be ignored.
    if (!_transportOwned || _received <= 0) {
      _log('ignore 1A0A done without an owned live session');
      return;
    }
    _log('file done for $_fileId');
    unawaited(_finalize(keepActive: false, reason: 'done'));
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

  /// Write the slices buffered while [fileId]'s sink was opening or its
  /// `1A/07` start was not on the wire yet.
  ///
  /// [epoch] restricts the replay to the start attempt that admitted the
  /// slices; entries from an older attempt for the same file id are discarded
  /// instead of leaking a previous take's burst into this one.
  ///
  /// Returns the number of payload bytes appended. Buffered frames are
  /// discarded when the session did not open for that file (stop/reject) or
  /// while a takeover head barrier is still waiting for its head.
  int _replayPendingSlices(int fileId, {int? epoch}) {
    if (_pendingSlices.isEmpty) return 0;
    if (_fileId != fileId || _sink == null) return 0;
    if (!_transportOwned) return 0;
    final buffered = <Uint8List>[];
    _pendingSlices.removeWhere((pending) {
      if (pending.fileId != fileId) return false;
      if (epoch != null && pending.startEpoch != epoch) return true;
      buffered.add(pending.raw);
      return true;
    });
    if (buffered.isEmpty) return 0;
    if (_requireHeadBoundary) {
      // Pre-head bursts can only be stale tail; never replay them into the
      // new take.
      _integritySuspect = true;
      _log('dropped ${buffered.length} buffered slices at the head boundary');
      return 0;
    }
    var written = 0;
    for (final raw in buffered) {
      written += _writeSlices(raw);
    }
    if (written > 0) {
      _received += written;
      _disarmPauseFinalize();
    }
    return written;
  }

  /// Report slices held for [target] as received-but-not-yet-written.
  ///
  /// They are excluded from [_received] (the export offset) until the guarded
  /// replay, so a start that never goes live cannot leave the counter ahead of
  /// the file on disk. Only the state shown while the session is still
  /// opening reflects them.
  void _publishPendingBytes(int target) {
    if (_fileId != target) return;
    final bytes = _received + _pendingBytesFor(target);
    if (bytes == _state.bytesReceived) return;
    if (_state.active) {
      _emit(_state.copyWith(bytesReceived: bytes));
      return;
    }
    _emit(
      RealtimeStreamState(
        fileId: target,
        // No path: the session is not active yet. Publishing a path here would
        // make the controller treat the buffered bytes as a finished export.
        bytesReceived: bytes,
        message: _state.message,
        sequenceGaps: _sequenceGaps,
        resumedSession: _resumedSession,
        integritySuspect: _integritySuspect,
        identityUnproven: _identityUnproven,
        takeToken: _currentTakeToken,
        quarantinedPath: _quarantinedPath,
      ),
    );
  }

  /// Payload bytes carried by the slices buffered for [fileId].
  int _pendingBytesFor(int fileId) {
    var bytes = 0;
    for (final pending in _pendingSlices) {
      if (pending.fileId == fileId) bytes += _payloadBytesOf(pending.raw);
    }
    return bytes;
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

  /// Decide whether a validated slice may be appended at [seq].
  ///
  /// Anchor semantics:
  ///  * [seq] below the expected value: only the immediate predecessor is a
  ///    legal tail retransmit and is dropped silently; anything older is an
  ///    out-of-order slice, marks the take suspect and counts a gap;
  ///  * [seq] at/above the expected value is accepted (gaps are counted when
  ///    the sequence is recorded).
  bool _checkSequenceForWrite(int seq) {
    final expected = _expectedSeq;
    if (expected == null) return true; // legacy unanchored baseline
    if (seq >= expected) return true;
    if (seq == expected - 1) {
      _log('ignore tail retransmit seq=$seq (expected=$expected)');
      return false;
    }
    _integritySuspect = true;
    _sequenceGaps++;
    _log(
      'drop out-of-order slice seq=$seq (expected=$expected, '
      'gaps=$_sequenceGaps)',
    );
    return false;
  }

  /// Track slice ordering inside the exported file.
  ///
  /// Missing/out-of-order slices break continuity. A slice dropped while it
  /// was still expected (no key / undecryptable) is recorded by
  /// [_noteDroppedSlice] and blocks complete publication until the same
  /// sequence is recovered. Duplicates and legal tail retransmits never reach
  /// this method.
  void _noteSliceSequence(int seq) {
    // A retransmitted plaintext slice of a previously dropped sequence
    // recovers that gap.
    if (_unresolvedDroppedSeqs.remove(seq)) {
      if (_sequenceGaps > 0) _sequenceGaps--;
      _log('recovered dropped slice seq=$seq (gaps=$_sequenceGaps)');
    }
    final expected = _expectedSeq;
    if (expected == null) {
      // Legacy unanchored resume: the first written slice is the baseline.
      _expectedSeq = seq + 1;
      _acceptedAnySliceThisSession = true;
      return;
    }
    if (seq > expected) {
      var missing = seq - expected;
      var coveredByDropped = 0;
      for (final dropped in _unresolvedDroppedSeqs) {
        if (dropped >= expected && dropped < seq) coveredByDropped++;
      }
      final extra = missing - coveredByDropped;
      if (extra > 0) _sequenceGaps += extra;
      if (!_acceptedAnySliceThisSession) {
        // The very first written slice skipped the anchored sequence: the
        // stream start is incomplete and cannot be published as complete.
        _integritySuspect = true;
      }
      _log(
        'slice sequence break: expected $expected got $seq '
        '(gaps=$_sequenceGaps)',
      );
    }
    _expectedSeq = seq + 1;
    _acceptedAnySliceThisSession = true;
  }

  /// Record a slice that was dropped before validation (no key / decryption
  /// failure / plaintext heuristic rejected it).
  void _noteDroppedSlice(int seq) {
    final expected = _expectedSeq;
    if (expected == null || seq < expected) return;
    if (!_unresolvedDroppedSeqs.add(seq)) return;
    _sequenceGaps++;
    _log('dropped slice seq=$seq (gaps=$_sequenceGaps)');
  }

  void _publishReceiving() {
    _emit(
      _state.copyWith(
        active: true,
        fileId: _fileId,
        path: _path,
        bytesReceived: _received,
        message:
            '${RealtimeStreamState.receivingMessagePrefix}${(_received / 1024).toStringAsFixed(1)} KB',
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
          message: '实时传输中…',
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
      // settle timer instead of leaving a live-looking session with no timer.
      onRecordingStopped();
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

  /// Invalidate and cancel the pause-settle timer (a re-arm/recovery happened).
  void _disarmPauseFinalize() {
    _pauseArmToken++;
    _idleFinalizeTimer?.cancel();
    _idleFinalizeTimer = null;
  }

  Future<String?> _finalize({
    required bool keepActive,
    required String reason,
    String emptyMessage = '',
    bool clearPending = true,
  }) {
    // stop()/finalize invalidates a queued next start synchronously, before
    // any await. A switch finalize keeps it: the pending file is exactly what
    // is starting next (and its buffered first slices must survive too).
    if (clearPending) {
      _pendingStartFileId = null;
      _pendingStartMode = null;
      _pendingStartTakeToken = null;
      _pendingStartTakeoverToken = null;
      _pendingStartIdentityUnproven = false;
      _pendingSlices.clear();
      // A stop already moved `_stopRequests` (which invalidates admission via
      // `_startingStopRequests`); other finalizes must not invalidate a
      // still-valid start that is opening its sink.
    }
    final inFlight = _finalizeInFlight;
    if (inFlight != null) return inFlight;

    final future = _finalizeOnce(
      keepActive: keepActive,
      reason: reason,
      emptyMessage: emptyMessage,
    );
    _finalizeInFlight = future;
    return future.whenComplete(() {
      if (identical(_finalizeInFlight, future)) {
        _finalizeInFlight = null;
      }
    });
  }

  Future<String?> _finalizeOnce({
    required bool keepActive,
    required String reason,
    required String emptyMessage,
  }) async {
    final epoch = ++_sessionEpoch;
    _disarmPauseFinalize();
    // A withheld progress copy belongs to the session that is detaching: drop
    // it here so the sink flush/close wait cannot deliver a stale active state.
    _progressThrottle.reset();
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = null;
    _transportOwned = false;
    // Snapshot the suspect inputs before the reset below; a sink failure that
    // only surfaces during flush/close is folded in after the try block.
    final integritySuspectAtDetach = _integritySuspect;
    final droppedAtDetach = _unresolvedDroppedSeqs.isNotEmpty;
    final suspectAtDetach =
        integritySuspectAtDetach ||
        _takeoverSession ||
        _writeFailed ||
        droppedAtDetach;
    final writeFailedAtDetach = _writeFailed;
    final identityUnproven = _identityUnproven;
    final path = _path;
    // A fresh open that quarantined the old bytes and then failed before
    // assigning `_fileId` still has to name the file id in its final state.
    final id = _fileId ?? _quarantinedFileId;
    final takeToken = id == null ? null : _fileTakeTokens[id];
    final quarantinedPath = _quarantinedPath;
    final bytes = _received;
    final gaps = _sequenceGaps;
    final resumed = _resumedSession;
    final sink = _sink;
    // Detach synchronously so late BLE slices cannot write to a sink while it
    // is being flushed/closed. The stop timer and file-done packet can race.
    _sink = null;
    _fileId = null;
    _path = null;
    _received = 0;
    _integritySuspect = false;
    _writeFailed = false;
    _identityUnproven = false;
    _requireHeadBoundary = false;
    _takeoverSession = false;
    _freshTake = false;
    _quarantinedPath = null;
    _quarantinedFileId = null;
    _keyedHeadRejected = false;
    // Keep `_expectedSeq` for a same-file pause/resume: the next session's
    // anchor must continue from the last accepted sequence, not reset to an
    // unanchored baseline. A fresh open or a different-file open re-anchors in
    // `_openSession`.
    _acceptedAnySliceThisSession = false;
    _unresolvedDroppedSeqs.clear();
    // Announcement state belongs to this session. Keep an announcement that
    // arrived after a new start request (switch); clear any older one.
    if (_announcedFileId != null) {
      final announcedRx = _announcedRxSeq;
      final startingRx = _startingRxSeq;
      if (startingRx == null ||
          announcedRx == null ||
          announcedRx <= startingRx) {
        _clearAnnouncement();
      }
    }
    // Test seam: lets a test hold the finalize wait open between detach and
    // sink flush/close. Production leaves it null (no extra await).
    final barrier = debugFinalizeBarrier;
    if (barrier != null) await barrier();
    // A failed flush/close means the bytes on disk are not proven complete.
    // Kept in a local so it dies with this finalize tail: a superseding
    // session must not inherit the failure.
    var finalizeWriteFailed = false;
    try {
      if (writeFailedAtDetach) {
        // The sink's open/write already errored and `done` consumed that
        // failure (the listener above set the flag): dart:io's
        // _StreamSinkImpl completes its internal `_controllerCompleter` only
        // when the error can be forwarded to an in-flight flush, so on this
        // path `flush()` would await a completer nobody will ever complete
        // and park this finalize forever. Record the failure and take the
        // suspect branch; the bytes on disk stay unproven either way.
        finalizeWriteFailed = true;
        _log('finalize flush skipped: sink already write-failed');
      } else {
        await sink?.flush();
      }
      // close() returns `done`, which has already completed with the error on
      // this path — it throws immediately into the catch instead of hanging.
      await sink?.close();
    } catch (e) {
      finalizeWriteFailed = true;
      _log('finalize flush/close failed: $e');
    }
    // Suspect inputs from detach time plus any sink failure that surfaced
    // while flushing/closing. A write failure must take the suspect branch:
    // no published path, no WAV conversion, no device-delete candidate.
    final suspect = suspectAtDetach || finalizeWriteFailed;

    _log('finalize reason=$reason path=$path bytes=$bytes suspect=$suspect');
    if (epoch != _sessionEpoch) {
      // A newer session opened (and bumped the generation) while this sink
      // was closing. Its state and its file key must survive; this tail is
      // stale and must not overwrite them.
      _log('finalize tail discarded (session superseded)');
      return path;
    }

    // A pause finalize drops the in-memory decryptor, but the persisted key
    // must already be on disk: the resume receives no new 1A07 head and can
    // only continue if `_openSession` can restore it.
    final keyWrite = _fileKeyWrite;
    if (keyWrite != null) {
      try {
        await keyWrite;
      } catch (_) {}
      if (epoch != _sessionEpoch) {
        // A newer session opened while the key store was being flushed; its
        // decryptor must not be cleared by this stale finalize.
        _log('finalize tail discarded (session superseded during key write)');
        return path;
      }
    }
    if (id != null) crypto.clearFile('$id');

    final suppressPublish =
        reason == RealtimeStreamState.takeSupersededFinalizeReason;
    if (path != null && bytes > 0) {
      if (suspect) {
        // Never leave a suspect take under the .opus name: it is not a
        // complete recording. Keep it only as a diagnostic file and publish
        // no path, so it is not registered, converted to WAV, or used as
        // proof for device-file deletion.
        final incomplete = await _renameIncomplete(path);
        if (epoch != _sessionEpoch) {
          _log('suspect finalize tail discarded (session superseded)');
          return null;
        }
        _emit(
          RealtimeStreamState(
            active: keepActive,
            fileId: id,
            path: null,
            bytesReceived: bytes,
            message: '实时文件不完整',
            finalizeReason: reason,
            sequenceGaps: gaps,
            resumedSession: resumed,
            integritySuspect: true,
            identityUnproven: identityUnproven,
            takeToken: takeToken,
            quarantinedPath: quarantinedPath,
          ),
        );
        _log('suspect export kept as diagnostic $incomplete');
        return null;
      }
      if (suppressPublish) {
        // The session was replaced by a new take for the same file id. Its
        // bytes belong to the previous take and must never be published /
        // registered / converted as the new take's result.
        _emit(
          RealtimeStreamState(
            active: keepActive,
            fileId: id,
            path: null,
            bytesReceived: bytes,
            message: '实时文件已被新录音接替',
            finalizeReason: reason,
            sequenceGaps: gaps,
            resumedSession: resumed,
            identityUnproven: identityUnproven,
            takeToken: takeToken,
            quarantinedPath: quarantinedPath,
          ),
        );
        return null;
      }
      _emit(
        RealtimeStreamState(
          active: keepActive,
          fileId: id,
          path: path,
          bytesReceived: bytes,
          message: keepActive ? '已暂停接收' : '实时文件已保存',
          finalizeReason: reason,
          sequenceGaps: gaps,
          resumedSession: resumed,
          identityUnproven: identityUnproven,
          takeToken: takeToken,
          quarantinedPath: quarantinedPath,
        ),
      );
      return path;
    }
    if (path != null) await _deleteIfEmpty(path, epoch: epoch);
    if (epoch != _sessionEpoch) {
      _log('empty finalize tail discarded (session superseded)');
      return null;
    }
    _emit(
      RealtimeStreamState(
        active: false,
        // A normal empty final names no file (the caller's switch/stop already
        // owns the transition). The file id is only published when a fresh
        // open quarantined the reused id and then failed before assigning
        // `_fileId`: the controller needs it to retire that id's old state.
        fileId: quarantinedPath == null ? null : id,
        message: emptyMessage,
        finalizeReason: reason,
        sequenceGaps: gaps,
        resumedSession: resumed,
        integritySuspect: integritySuspectAtDetach || droppedAtDetach,
        identityUnproven: quarantinedPath == null ? false : identityUnproven,
        takeToken: quarantinedPath == null ? null : takeToken,
        quarantinedPath: quarantinedPath,
      ),
    );
    return null;
  }

  /// Rename a suspect export to `<path>.incomplete` (not a playable take).
  ///
  /// The invariant is that a suspect take never keeps the `.opus` name: if the
  /// rename fails, copy to the diagnostic name and remove the `.opus`. The
  /// device file remains the authoritative copy either way.
  Future<String?> _renameIncomplete(String path) async {
    final target = '$path.incomplete';
    try {
      final incomplete = File(target);
      if (await incomplete.exists()) await incomplete.delete();
      await File(path).rename(target);
      return target;
    } catch (e) {
      _log('could not rename $path incomplete: $e');
    }
    // A canonical name that is itself a symlink (an unopenable export leaves
    // the broken link behind) cannot be moved through File: every dart:io
    // File op follows the link and reports ENOENT. Move the link itself so
    // the complete `.opus` name does not survive the finalize.
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.link) {
        await Link(path).rename(target);
        return target;
      }
    } catch (e) {
      _log('could not rename $path link incomplete: $e');
    }
    try {
      final source = File(path);
      await source.copy(target);
      await source.delete();
      return target;
    } catch (e) {
      _log('could not preserve $path as $target: $e');
    }
    try {
      // Last resort: never leave a suspect take under the complete `.opus`
      // name. The device still holds the original recording.
      await File(path).delete();
      _log('removed suspect .opus $path (device copy is authoritative)');
    } catch (e) {
      _log('could not remove suspect .opus $path: $e');
    }
    return null;
  }

  /// A session that never received audio must not leave a 0-byte export
  /// behind; it would show up as an unplayable recording.
  ///
  /// [epoch] guards a newer session that may have opened the same file while
  /// this finalize was closing: never unlink a path another sink now owns.
  Future<void> _deleteIfEmpty(String path, {int? epoch}) async {
    try {
      if (epoch != null && epoch != _sessionEpoch) return;
      final file = File(path);
      if (await file.exists() && await file.length() == 0) {
        if (epoch != null && epoch != _sessionEpoch) return;
        await file.delete();
        _log('removed empty $path');
      }
    } catch (e) {
      _log('could not remove empty $path: $e');
    }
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

  Future<Directory> _exportDir() => AppPaths.ensureExportsDirectory();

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

/// A `1A/08` slice received before its file's append sink was open.
class _PendingSlice {
  const _PendingSlice(this.fileId, this.raw, this.startEpoch, this.takeToken);

  /// File announced by the `1A/06` (or requested by the explicit start) that
  /// preceded the slice.
  final int fileId;
  final Uint8List raw;

  /// Start attempt and take identity that admitted this slice. A replay only
  /// consumes entries from its own attempt; entries from an older take are
  /// dropped instead of being appended to the new file.
  final int? startEpoch;
  final int? takeToken;
}

/// File name for a quarantined export.
///
/// The device file id stays the leading token (so the origin stays readable)
/// and the original suffix is preserved for a manual restore. The result is
/// deliberately not an [ExportCatalog.isSupportedExportPath] name: the local
/// library scan must never present a quarantined take as the current one.
String quarantinedExportFileName(String name, int? takeToken, int micros) {
  const suffixes = <String>[
    '.opus.incomplete',
    '.opus.part',
    '.opus.bin',
    '.opus',
    '.wav',
    '.ogg',
  ];
  var suffix = '';
  for (final candidate in suffixes) {
    if (name.endsWith(candidate)) {
      suffix = candidate;
      break;
    }
  }
  final stem = suffix.isEmpty
      ? name
      : name.substring(0, name.length - suffix.length);
  return '$stem.quarantined-${takeToken ?? 'legacy'}-$micros$suffix';
}

/// The guarded `1A/07` write was cancelled because its session is gone.
class _StartAbandoned implements Exception {
  const _StartAbandoned();

  @override
  String toString() => 'start abandoned before its 1A/07 was written';
}

/// 64-bit content hash used to distinguish a BLE retransmit (same sequence,
/// same bytes) from a conflicting duplicate (same sequence, different bytes).
int _chunkHash(List<int> bytes) {
  var low = 0x811c9dc5;
  var high = 0x9e3779b9;
  for (final value in bytes) {
    final b = value & 0xFF;
    low = ((low ^ b) * 0x01000193) & 0xFFFFFFFF;
    high = ((high + b) * 0x85EBCA6B + (low >> 16)) & 0xFFFFFFFF;
  }
  return (high << 32) | low;
}

/// Local, per-file AES-CTR material used to resume a realtime transfer after
/// pause or an app relaunch. This is local-only data for the user's own
/// recordings; it is never sent anywhere.
///
/// [write]/[remove] are serialized through one internal queue: their
/// read-modify-write cycles must not interleave, or one call overwrites the
/// other's entry. The table itself lands atomically (temp file + fsync +
/// rename), so a crash mid-write leaves the previous table intact. [read]
/// deliberately stays lock-free: seeing a slightly stale table only means a
/// key is not restored and slices keep dropping (fail-closed, no noise), it
/// can never corrupt anything.
class RealtimeFileKeyStore {
  File? _file;

  /// Tail of the serialized write/remove chain. Failures are absorbed by
  /// [_enqueue] so one broken operation cannot poison the ones behind it.
  Future<void> _queue = Future<void>.value();

  Future<File> _path() async {
    final cached = _file;
    if (cached != null) return cached;
    return _file = await AppPaths.supportFile('realtime_file_keys.json');
  }

  /// Runs [task] after every previously queued store operation completed.
  Future<void> _enqueue(Future<void> Function() task) {
    final result = _queue.then((_) => task());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Atomically replaces the table: write a temp file with fsync, then rename
  /// it over the live table. On failure the temp file is removed and the
  /// previous table survives untouched.
  Future<void> _writeAll(Map<String, dynamic> all) async {
    final file = await _path();
    final tmp = File('${file.path}.tmp');
    try {
      await tmp.writeAsString(jsonEncode(all), flush: true);
      await tmp.rename(file.path);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {
        // A leftover temp file is inert; never mask the original error.
      }
      rethrow;
    }
  }

  Future<FileDecryptMaterial?> read(String fileId) async {
    try {
      final file = await _path();
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final entry = decoded[fileId];
      if (entry is! Map) return null;
      final key = _hexToBytes(entry['key']);
      final nonce = _hexToBytes(entry['nonce']);
      if (key == null || nonce == null) return null;
      return FileDecryptMaterial(key: key, nonce: nonce);
    } catch (e) {
      stderr.writeln('[Realtime] file key read failed: $e');
      return null;
    }
  }

  Future<void> write(String fileId, FileDecryptMaterial material) {
    return _enqueue(() async {
      try {
        final file = await _path();
        Map<String, dynamic> all = <String, dynamic>{};
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map) {
            all = decoded.map((k, v) => MapEntry('$k', v));
          }
        }
        all[fileId] = <String, dynamic>{
          'key': _bytesToHex(material.key),
          'nonce': _bytesToHex(material.nonce),
          'savedAt': DateTime.now().toIso8601String(),
        };
        if (all.length > 16) {
          final entries = all.entries.toList()
            ..sort((a, b) {
              final av = a.value is Map ? '${a.value['savedAt']}' : '';
              final bv = b.value is Map ? '${b.value['savedAt']}' : '';
              return av.compareTo(bv);
            });
          for (final e in entries.take(all.length - 16)) {
            all.remove(e.key);
          }
        }
        await _writeAll(all);
      } catch (e) {
        // Never throw: the key write is fire-and-forget for the head path and
        // awaited by the pause finalize. The old table survives; a resume
        // without the key keeps dropping slices (fail-closed) instead of
        // decrypting them into noise.
        stderr.writeln('[Realtime] file key write failed: $e');
      }
    });
  }

  /// Forgets a file's persisted key material.
  ///
  /// A fresh take preserves the old material next to its quarantined export
  /// and then removes the live entry: a later plaintext resume of the new take
  /// must never restore the previous take's key.
  Future<void> remove(String fileId) {
    return _enqueue(() async {
      try {
        final file = await _path();
        if (!await file.exists()) return;
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map || !decoded.containsKey(fileId)) return;
        decoded.remove(fileId);
        await _writeAll(decoded.map((k, v) => MapEntry('$k', v)));
      } catch (e) {
        // Same contract as [write]: absorb the failure, keep the old table.
        stderr.writeln('[Realtime] file key remove failed: $e');
      }
    });
  }
}

String _bytesToHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List? _hexToBytes(Object? value) {
  if (value is! String || value.isEmpty || value.length.isOdd) return null;
  final out = Uint8List(value.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final b = int.tryParse(value.substring(i * 2, i * 2 + 2), radix: 16);
    if (b == null) return null;
    out[i] = b;
  }
  return out;
}
