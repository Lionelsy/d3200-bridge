/// Persistent identity for one microphone take.
///
/// The App, the device key and a background/pre-start resume can all stream a
/// file with the same numeric device id. Appending is only allowed when the
/// caller can prove it continues the *same* take; every other case opens a
/// fresh export (the old bytes are kept in `exports/.quarantine`). This module
/// is deliberately pure Dart: it holds the state machine, the invalidation
/// rules and the JSON model, so the decision can be tested without Flutter,
/// BLE or the filesystem.
library;

/// Who started the take.
enum TakeOwner {
  /// This App sent `0x18/82 01`.
  app,

  /// The device key (or another host) started it.
  device,

  /// A pre-start/backlog file the device resumed before its post-start
  /// `1A06`. Such audio is never this App take's own file.
  background,
}

/// Lifecycle of a [TakeIdentity].
///
/// The journal stores a *historical high-water mark*, not the take's current
/// state: a later write may never move a take back to an earlier phase (a
/// long-pause resume keeps `paused`, a failed stop keeps `stopping`). Callers
/// must use this ordering, not `phase` alone, to decide what a write means.
enum TakePhase {
  /// A start is being prepared, before `0x18/82 01` was written. It carries no
  /// usable token and can never be resumed.
  preparing,

  /// `0x18/82 01` succeeded; no live file is bound yet.
  starting,

  /// The realtime stream is active for this take/file.
  live,

  /// The device confirmed a pause (`0x18/82` status 2).
  paused,

  /// The App asked to stop (`0x18/82 00`) but no terminal final has arrived.
  stopping,

  /// The take ended with a terminal proof (`0x18/82` status 0 or `1A0A`).
  finalized,

  /// The link dropped or the take was superseded before a terminal proof.
  interrupted,

  /// A newer take/file boundary replaced this identity. It must never be
  /// resumed or used as delete proof.
  superseded,
}

/// Monotonic ordering of [TakePhase] for the durable journal.
///
/// `finalized` and `superseded` share the terminal rank: both end the take and
/// neither may be followed by a resumable phase. The store rejects any write
/// whose rank is below the entry's current rank (fail closed), which is what
/// keeps `paused`/`finalized` from silently turning back into `live` when a
/// late realtime frame arrives.
int takePhaseRank(TakePhase phase) {
  switch (phase) {
    case TakePhase.preparing:
      return 0;
    case TakePhase.starting:
      return 1;
    case TakePhase.live:
      return 2;
    case TakePhase.paused:
      return 3;
    case TakePhase.stopping:
      return 4;
    case TakePhase.interrupted:
      return 5;
    case TakePhase.finalized:
    case TakePhase.superseded:
      return 6;
  }
}

/// How the next live start should open its local export.
enum TakeOpenMode {
  /// A new take: quarantine same-id exports and start at offset 0.
  fresh,

  /// The same take continues; append only when the stream can prove it.
  resume,

  /// Historical/pre-token behavior (direct/test callers only).
  legacy,
}

/// One take's durable identity.
class TakeIdentity {
  const TakeIdentity({
    required this.token,
    required this.fileId,
    required this.owner,
    required this.phase,
    required this.startedAt,
    required this.updatedAt,
    this.deviceSerial,
    this.transportDurationMs,
    this.preStartIds = const <int>{},
    this.exactPath,
    this.fileIdWasPreExisting = false,
    this.liveObserved = false,
    this.identityUnproven = false,
  });

  /// App tokens are positive clock-derived values; device/background tokens
  /// use a negative namespace. `0` is only valid for [TakePhase.preparing].
  final int token;

  /// Device file id bound to the take, when known.
  final int? fileId;

  final TakeOwner owner;

  /// Historical high-water mark of the take's lifecycle (see [takePhaseRank]).
  ///
  /// It is deliberately *not* the current state: a resume after a long pause
  /// keeps `paused` and a failed stop keeps `stopping`. Only the store may
  /// advance it, and it never moves backwards.
  final TakePhase phase;

  /// Local clock before the App start (or first observation for a device
  /// take). Used for the RTC-compatibility gate.
  final DateTime startedAt;

  final DateTime updatedAt;

  /// BLE device id that owned the take. File ids are only unique per device.
  final String? deviceSerial;

  /// Raw `currentTransportDuration` observed with this take. The unit has not
  /// been verified on hardware, so this is only an advisory/veto value.
  ///
  /// `<= 0` and `null` both mean "unknown" (a missing list field parses as 0).
  /// Only a *known* value that moved *backwards* invalidates a resume; a pause
  /// followed by a resume grows the value, which is expected and never a
  /// conflict. Equality alone never proves a take either.
  final int? transportDurationMs;

  /// Device file ids that already existed before the App start.
  final Set<int> preStartIds;

  /// Exact local export path the take wrote (`<exports>/<fileId>.opus`).
  ///
  /// Delete candidates and sidecar retirement are bound to this path; a mere
  /// file id is not proof that a sidecar belongs to this take.
  final String? exactPath;

  /// The App started while this id already existed and a post-start `1A06`
  /// named it. The id may have been reused: never delete or resume it.
  final bool fileIdWasPreExisting;

  /// Whether this identity's own journal recorded a live edge for the take.
  ///
  /// This is a historical, monotonic fact: once a take reached `live` it stays
  /// `true`, even after a pause or a lower-phase late write. It is the proof a
  /// device take needs before a pause may keep its identity proven; it does
  /// not grant App ownership, a delete candidate, or a cross-process resume.
  final bool liveObserved;

  /// Ownership could not be proven (missing journal, device clock mismatch,
  /// cross-process ambiguity). Fresh only; never append or delete.
  ///
  /// For a device take `false` only means that this take's own fresh/live
  /// boundary was proven (see [liveObserved]); it is never App ownership
  /// proof, never delete proof, and never a cross-process resume proof.
  final bool identityUnproven;

  /// Session key in the journal (owner + token + start instant).
  String get key => '${owner.name}:$token:${startedAt.microsecondsSinceEpoch}';

  bool get isTerminal =>
      phase == TakePhase.finalized || phase == TakePhase.superseded;

  bool get isResumablePhase =>
      phase == TakePhase.starting ||
      phase == TakePhase.live ||
      phase == TakePhase.paused ||
      phase == TakePhase.stopping ||
      phase == TakePhase.interrupted;

  bool get canResume =>
      owner == TakeOwner.app &&
      token > 0 &&
      fileId != null &&
      fileId! > 0 &&
      isResumablePhase &&
      !preStartIds.contains(fileId!) &&
      !fileIdWasPreExisting &&
      !identityUnproven;

  TakeIdentity copyWith({
    int? token,
    int? fileId,
    TakeOwner? owner,
    TakePhase? phase,
    DateTime? startedAt,
    DateTime? updatedAt,
    String? deviceSerial,
    int? transportDurationMs,
    Set<int>? preStartIds,
    String? exactPath,
    bool? fileIdWasPreExisting,
    bool? liveObserved,
    bool? identityUnproven,
  }) => TakeIdentity(
    token: token ?? this.token,
    fileId: fileId ?? this.fileId,
    owner: owner ?? this.owner,
    phase: phase ?? this.phase,
    startedAt: startedAt ?? this.startedAt,
    updatedAt: updatedAt ?? this.updatedAt,
    deviceSerial: deviceSerial ?? this.deviceSerial,
    transportDurationMs: transportDurationMs ?? this.transportDurationMs,
    preStartIds: preStartIds ?? this.preStartIds,
    exactPath: exactPath ?? this.exactPath,
    fileIdWasPreExisting: fileIdWasPreExisting ?? this.fileIdWasPreExisting,
    // The field is monotonic: a copy can set it but never clear it.
    liveObserved: (liveObserved ?? false) || this.liveObserved,
    identityUnproven: identityUnproven ?? this.identityUnproven,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'token': token,
    'fileId': fileId,
    'owner': owner.name,
    'phase': phase.name,
    'startedAt': startedAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'deviceSerial': deviceSerial,
    'transportDurationMs': transportDurationMs,
    'preStartIds': preStartIds.toList()..sort(),
    'exactPath': exactPath,
    'fileIdWasPreExisting': fileIdWasPreExisting,
    'liveObserved': liveObserved,
    'identityUnproven': identityUnproven,
  };

  /// Parses one journal entry. Unknown owners/phases or malformed tokens are
  /// rejected (the caller skips the entry instead of guessing).
  static TakeIdentity? fromJson(Object? value) {
    if (value is! Map) return null;
    final map = value.map((key, entry) => MapEntry('$key', entry));
    final token = map['token'];
    final fileId = map['fileId'];
    final startedAt = _parseDate(map['startedAt']);
    final updatedAt = _parseDate(map['updatedAt']) ?? startedAt;
    final owner = _parseOwner(map['owner']);
    final phase = _parsePhase(map['phase']);
    if (token is! num || token.toInt() != token) return null;
    if (fileId != null && (fileId is! num || fileId.toInt() != fileId)) {
      return null;
    }
    if (startedAt == null || updatedAt == null) return null;
    if (owner == null || phase == null) return null;
    final rawPreStart = map['preStartIds'];
    final preStart = <int>{};
    if (rawPreStart is Iterable) {
      for (final entry in rawPreStart) {
        if (entry is num && entry.toInt() == entry) preStart.add(entry.toInt());
      }
    }
    final duration = map['transportDurationMs'];
    final exactPath = map['exactPath'];
    final deviceSerial = map['deviceSerial'];
    return TakeIdentity(
      token: token.toInt(),
      fileId: fileId is num ? fileId.toInt() : null,
      owner: owner,
      phase: phase,
      startedAt: startedAt,
      updatedAt: updatedAt,
      deviceSerial: deviceSerial is String ? deviceSerial : null,
      // The journal only stores a positive observation (`null` = unknown); a
      // missing list field parses as 0. Normalize legacy/non-positive values
      // on load so a zero can never be mistaken for a real duration.
      transportDurationMs: duration is num && duration.toInt() > 0
          ? duration.toInt()
          : null,
      preStartIds: preStart,
      exactPath: exactPath is String ? exactPath : null,
      fileIdWasPreExisting: map['fileIdWasPreExisting'] == true,
      // Schema v1 gained this field without a version bump: a legacy row has
      // no key, and a legacy `live` row is the one case where its phase itself
      // proves the live edge.
      liveObserved: map['liveObserved'] == true || phase == TakePhase.live,
      identityUnproven: map['identityUnproven'] == true,
    );
  }

  static DateTime? _parseDate(Object? value) {
    if (value is! String) return null;
    return DateTime.tryParse(value);
  }

  static TakeOwner? _parseOwner(Object? value) {
    if (value is! String) return null;
    for (final owner in TakeOwner.values) {
      if (owner.name == value) return owner;
    }
    return null;
  }

  static TakePhase? _parsePhase(Object? value) {
    if (value is! String) return null;
    for (final phase in TakePhase.values) {
      if (phase.name == value) return phase;
    }
    return null;
  }
}

/// Everything the policy needs to know about one live-start request.
class TakeOpenFacts {
  const TakeOpenFacts({
    required this.fileId,
    required this.callerToken,
    required this.callerOwner,
    this.identity,
    this.deviceSerial,
    this.transportDurationMs,
    this.deviceReportsSameFile,
    this.fileWasPreExisting = false,
    this.terminal = false,
    this.streamHasToken = false,
    this.streamToken,
    this.streamLive = false,
    this.explicitResume = false,
  });

  final int fileId;

  /// Identity the caller wants to present (App token, device token, or null).
  final int? callerToken;

  final TakeOwner callerOwner;

  /// Persisted identity for [fileId], if the journal has one.
  final TakeIdentity? identity;

  final String? deviceSerial;

  /// `currentTransportDuration` observed with the current device report.
  final int? transportDurationMs;

  /// `true`/`false` when the device is known to report this exact file as its
  /// current transport; null when that is unknown.
  final bool? deviceReportsSameFile;

  /// The current start belongs to a take whose pre-start inventory already
  /// contained [fileId].
  final bool fileWasPreExisting;

  /// A stop/done/new-take boundary for this take was already observed.
  final bool terminal;

  /// The in-process stream already opened [fileId] with [streamToken]. This is
  /// same-process evidence; a cold restart has no stream token.
  final bool streamHasToken;
  final int? streamToken;

  /// The stream's sink for [fileId] is still open *and* was opened by
  /// [callerToken]. This is the only in-process proof that the paused take
  /// never finalized, so a long pause (sink closed) can never fake it.
  final bool streamLive;

  /// The user explicitly asked to resume this exact take/file in this process.
  /// It is one piece of evidence, never a bypass of the rest of the policy.
  final bool explicitResume;
}

/// Result of the identity decision.
class TakeOpenPlan {
  const TakeOpenPlan({
    required this.mode,
    required this.token,
    required this.reason,
    this.identityUnproven = false,
  });

  final TakeOpenMode mode;
  final int? token;
  final String reason;
  final bool identityUnproven;

  @override
  String toString() =>
      'TakeOpenPlan(mode=${mode.name}, token=$token, reason=$reason, '
      'identityUnproven=$identityUnproven)';
}

/// Pure append/fresh decision.
///
/// The rule is fail-closed: append only when the same take can be proven;
/// otherwise open fresh (which preserves the old bytes in quarantine).
class TakeIdentityPolicy {
  const TakeIdentityPolicy();

  /// File ids before this instant are not treated as device RTC timestamps.
  static const double _minFileIdEpochSeconds = 1e9;
  static const double _maxFileIdEpochSeconds = 2e10;

  /// Measured D3200 RTC lag plus whole-second truncation. Same allowance the
  /// post-start `1A06` admission uses.
  static const Duration deviceClockSkewAllowance = Duration(seconds: 5);

  TakeOpenPlan decideTakeOpen(TakeOpenFacts f) {
    final token = f.callerToken;
    if (token == null || token == 0) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: null,
        reason: 'no take token',
        identityUnproven:
            f.streamHasToken || f.identity != null || f.fileWasPreExisting,
      );
    }
    if (f.terminal) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'take already ended',
      );
    }

    final identity = f.identity;
    // The live sink is the only in-process proof that this take never
    // finalized: it must still be open *and* have been opened by this caller
    // token. A token map that is never pruned is not enough (a long pause
    // closes the sink and the take must then fail closed).
    final inProcessLive =
        f.streamLive && f.streamHasToken && f.streamToken == token;
    if (identity == null) {
      // Same-process resume: the stream still writes this file under this
      // token. A cold process (or a closed sink) has no such evidence and must
      // open fresh (this is the null==null cold-resume bug).
      if (inProcessLive) {
        return TakeOpenPlan(
          mode: TakeOpenMode.resume,
          token: token,
          reason: 'in-process stream identity',
        );
      }
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'no persisted identity',
        identityUnproven: f.streamHasToken || f.fileWasPreExisting,
      );
    }

    if (identity.token != token) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'file id belongs to another take',
      );
    }
    if (identity.owner != f.callerOwner) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'take owner changed',
        identityUnproven: identity.owner == TakeOwner.app,
      );
    }
    if (identity.fileId == null || identity.fileId != f.fileId) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'identity does not name this file',
      );
    }
    // A still-open sink under this token is direct evidence that this
    // in-process write continues, not merely that a token was ever issued. It
    // is therefore evaluated before the historical ownership gates
    // (`identityUnproven`/pre-existing): a short pause that never finalized
    // appends, while a closed sink (long pause) falls through to those gates
    // and fails closed. A terminal identity still opens fresh first, so a real
    // stop can never turn into an append on a reused id.
    if (inProcessLive) {
      if (identity.isTerminal) {
        return TakeOpenPlan(
          mode: TakeOpenMode.fresh,
          token: token,
          reason: 'terminal phase ${identity.phase.name}',
        );
      }
      return TakeOpenPlan(
        mode: TakeOpenMode.resume,
        token: token,
        reason: 'in-process live stream identity',
      );
    }
    if (identity.identityUnproven) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'persisted identity was unproven',
        identityUnproven: true,
      );
    }
    if (identity.fileIdWasPreExisting ||
        f.fileWasPreExisting ||
        identity.preStartIds.contains(f.fileId)) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'file id was in the pre-start inventory',
        identityUnproven: true,
      );
    }
    if (identity.isTerminal) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'terminal phase ${identity.phase.name}',
      );
    }
    if (identity.phase == TakePhase.preparing || !identity.isResumablePhase) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'phase ${identity.phase.name} is not resumable',
        identityUnproven: identity.owner == TakeOwner.app,
      );
    }
    if (identity.deviceSerial != f.deviceSerial) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'device id changed',
        identityUnproven: true,
      );
    }
    if (!_fileIdTimeCompatible(f.fileId, identity.startedAt)) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'file id time is not compatible with the take',
        identityUnproven: true,
      );
    }

    // The advisory duration can only veto a resume when both sides are known
    // (`> 0`; a missing list field parses as 0 = unknown) and the value moved
    // *backwards*. A pause→resume grows it, which is expected, not a conflict.
    if (_durationMovedBackwards(
      identity.transportDurationMs,
      f.transportDurationMs,
    )) {
      return TakeOpenPlan(
        mode: TakeOpenMode.fresh,
        token: token,
        reason: 'transport duration moved backwards',
        identityUnproven: true,
      );
    }
    final durationMatches =
        _knownDuration(identity.transportDurationMs) != null &&
        _knownDuration(identity.transportDurationMs) ==
            _knownDuration(f.transportDurationMs);

    switch (f.callerOwner) {
      case TakeOwner.background:
        return TakeOpenPlan(
          mode: TakeOpenMode.fresh,
          token: token,
          reason: 'background takes never resume an App take',
          identityUnproven: true,
        );
      case TakeOwner.device:
        if (identity.phase == TakePhase.starting) {
          // A device take has no local export to continue before its first
          // live edge, so this open is always fresh. The row itself is only
          // unproven when the device already pins this exact id to another
          // file; after a real live edge the row can carry that proof.
          return TakeOpenPlan(
            mode: TakeOpenMode.fresh,
            token: token,
            reason: 'device take has no live edge yet',
            identityUnproven: f.deviceReportsSameFile == false,
          );
        }
        if (identity.phase == TakePhase.paused) {
          // A pause closes the live sink. Appending again is only allowed
          // when this identity's own journal proved that it reached live
          // *and* the device still reports this exact file as its current
          // transport. A pre-live pause has no `liveObserved`, so a same-id
          // report alone can never turn it into an append (R28f ①/②); the
          // user's resume hint is intent, not proof of the same take.
          if (identity.liveObserved &&
              (inProcessLive || f.deviceReportsSameFile == true)) {
            return TakeOpenPlan(
              mode: TakeOpenMode.resume,
              token: token,
              reason: 'device take paused on the same file',
            );
          }
          return TakeOpenPlan(
            mode: TakeOpenMode.fresh,
            token: token,
            reason: 'device take pause is not provable',
            identityUnproven: true,
          );
        }
        if (identity.liveObserved &&
            durationMatches &&
            f.deviceReportsSameFile == true) {
          return TakeOpenPlan(
            mode: TakeOpenMode.resume,
            token: token,
            reason: 'device take matched by transport duration',
          );
        }
        return TakeOpenPlan(
          mode: TakeOpenMode.fresh,
          token: token,
          reason: 'device take boundary is not provable',
          identityUnproven: true,
        );
      case TakeOwner.app:
        if (identity.phase == TakePhase.interrupted &&
            f.deviceReportsSameFile != true) {
          return TakeOpenPlan(
            mode: TakeOpenMode.fresh,
            token: token,
            reason: 'interrupted take without a current-file report',
            identityUnproven: true,
          );
        }
        if (identity.phase == TakePhase.paused) {
          // A pause means the live sink is gone. Appending is only allowed
          // with *current* evidence that the device still owns this file in
          // this take: the sink survived, the user explicitly resumed, or the
          // device reports this exact file. A cold/reused id without one of
          // those opens fresh (old bytes are quarantined). The sink check
          // requires the same still-open token, not a historical token map.
          final sameTake =
              inProcessLive ||
              (f.explicitResume && f.deviceReportsSameFile != false) ||
              f.deviceReportsSameFile == true;
          if (!sameTake) {
            return TakeOpenPlan(
              mode: TakeOpenMode.fresh,
              token: token,
              reason: 'paused take without a current-file report',
              identityUnproven: true,
            );
          }
        }
        return TakeOpenPlan(
          mode: TakeOpenMode.resume,
          token: token,
          reason: 'same App take',
        );
    }
  }

  /// `null` and non-positive values both mean "unknown".
  static int? _knownDuration(int? value) =>
      value == null || value <= 0 ? null : value;

  /// A resume may never move a known duration backwards; growth (pause then
  /// resume) and unknowns are not conflicts.
  static bool _durationMovedBackwards(int? persisted, int? current) {
    final was = _knownDuration(persisted);
    final now = _knownDuration(current);
    if (was == null || now == null) return false;
    return now < was;
  }

  /// Device file ids are whole-second RTC values. A file dated before the
  /// take start (beyond the measured skew) cannot be the same take.
  static bool _fileIdTimeCompatible(int fileId, DateTime startedAt) {
    if (fileId <= _minFileIdEpochSeconds || fileId >= _maxFileIdEpochSeconds) {
      return false;
    }
    final fileDate = DateTime.fromMillisecondsSinceEpoch(fileId * 1000);
    final startSecond = DateTime.fromMillisecondsSinceEpoch(
      (startedAt.millisecondsSinceEpoch ~/ 1000) * 1000,
    );
    return !fileDate.isBefore(startSecond.subtract(deviceClockSkewAllowance));
  }
}
