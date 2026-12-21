part of '../realtime_stream.dart';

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
    String? messageKey,
    this.finalizeReason,
    this.sequenceGaps = 0,
    this.resumedSession = false,
    this.integritySuspect = false,
    this.identityUnproven = false,
    this.takeToken,
    this.quarantinedPath,
  }) : _messageKeyOverride = messageKey;

  final bool active;
  final int? fileId;
  final String? path;
  final int bytesReceived;
  final String message;

  /// Explicit semantic key set by producers that know the message meaning
  /// without inspecting localized text.
  ///
  /// When non-null, [messageKey] returns this value verbatim, so a producer
  /// can keep the progress identity stable after its message is localized.
  final String? _messageKeyOverride;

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
  /// An explicit `messageKey` passed at construction (or through [copyWith])
  /// wins. Otherwise every `实时接收 N KB` progress text maps to
  /// [progressMessageKey] for backward compatibility, and all other messages
  /// keep their own text. Compare this key (plus [bytesReceived]) to detect a
  /// meaningful message change without treating a 50 Hz byte counter as a
  /// state edge.
  String get messageKey =>
      _messageKeyOverride ??
      (message.startsWith(receivingMessagePrefix)
          ? progressMessageKey
          : message);

  RealtimeStreamState copyWith({
    bool? active,
    int? fileId,
    String? path,
    int? bytesReceived,
    String? message,
    String? messageKey,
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
    bool clearMessageKey = false,
  }) {
    return RealtimeStreamState(
      active: active ?? this.active,
      fileId: clearFile ? null : (fileId ?? this.fileId),
      path: clearFile ? null : (path ?? this.path),
      bytesReceived: bytesReceived ?? this.bytesReceived,
      message: message ?? this.message,
      messageKey: clearMessageKey
          ? null
          : (messageKey ?? _messageKeyOverride),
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
