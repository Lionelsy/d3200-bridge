import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import '../platform/app_log.dart';
import '../platform/app_paths.dart';
import 'take_identity.dart';

/// Durable journal of take identities.
///
/// Layout (`<support>/AnkerRecorder/take_identity.json`):
///
/// ```json
/// {
///   "version": 1,
///   "lastIssuedToken": 1700000000000,
///   "lastDeviceToken": -3,
///   "takes": [ { ...TakeIdentity... } ],
///   "fileIndex": { "1700000000": 1700000000000 }
/// }
/// ```
///
/// Writes are serial, latest-wins and atomic: a temp file is flushed, the old
/// file is copied to `.bak`, then the temp file is renamed over the target.
/// After a `.bak` recovery the first write refreshes `.bak` from the new main
/// instead, so a damaged main can never overwrite the only good generation. A
/// failed load is fail-closed (empty journal + log, never a guess) and a
/// failed write marks every token in that batch as unpersisted so the caller
/// can refuse to resume or delete from it.
class TakeIdentityStore {
  TakeIdentityStore({
    this.enabled = true,
    this.debugFile,
    this.maxTakes = 64,
  }) {
    if (enabled) _active.add(this);
  }

  /// Test injection: use this file instead of the real Support location.
  @visibleForTesting
  static File? debugFileOverride;

  static const int schemaVersion = 1;
  static const int maxPreparingEntries = 2;

  final bool enabled;
  final int maxTakes;

  /// Test injection: use this file instead of the real Support location.
  File? debugFile;

  static final Set<TakeIdentityStore> _active = <TakeIdentityStore>{};

  final List<TakeIdentity> _takes = <TakeIdentity>[];
  final Map<int, int> _fileIndex = <int, int>{};
  final Set<int> _failedTokens = <int>{};

  int lastIssuedToken = 0;
  int lastDeviceToken = 0;

  bool _loaded = false;
  bool _loadFailed = false;
  bool _writing = false;
  bool _dirty = false;
  int _revision = 0;
  int _writtenRevision = 0;
  int _committedWrites = 0;
  Future<void> _writeChain = Future<void>.value();

  /// The loaded journal came from `.bak` because the main file was unreadable.
  ///
  /// It is a generation behind: [load] marks its non-terminal rows unproven.
  /// The first write must not copy the damaged main over the only good `.bak`;
  /// it commits the new main and then refreshes `.bak` from it.
  bool _loadedFromBackup = false;

  /// Phases already rejected for a token; one log per (token, phase) pair.
  final Set<String> _rejectedPhaseLog = <String>{};

  /// Successful `_writeOnce` calls since construction (test diagnostic).
  @visibleForTesting
  int get debugCommittedWrites => _committedWrites;

  bool get isEnabled => enabled;
  bool get isLoaded => _loaded | !enabled;

  /// True when the initial read could not be trusted. Resume and delete stay
  /// disabled for the process; writing a new identity does not clear it.
  bool get loadFailed => _loadFailed;

  /// Tokens whose most recent persisted write failed.
  Set<int> get failedTokens => Set<int>.unmodifiable(_failedTokens);

  /// True when [token] is known only in memory after a failed write.
  bool hasUnpersistedToken(int token) => _failedTokens.contains(token);

  /// All identities, newest first (for tests/diagnostics).
  List<TakeIdentity> get takes =>
      List<TakeIdentity>.unmodifiable(_sortedNewestFirst());

  TakeIdentity? identityForToken(int token) {
    TakeIdentity? found;
    for (final take in _takes) {
      if (take.token != token) continue;
      if (found == null || take.updatedAt.isAfter(found.updatedAt)) found = take;
    }
    return found;
  }

  /// Compares two identities newest-first without trusting the wall clock for
  /// different tokens.
  ///
  /// Positive App tokens are issued monotonically, so a larger token is newer
  /// even when the clock froze or moved backwards and an older take was
  /// written later. Negative device/background tokens are also monotonic: the
  /// more negative token was issued later. Rows of the *same* token, and
  /// cross-namespace / preparing (token 0) rows, keep the historical
  /// `updatedAt` order.
  static int _compareNewestFirst(TakeIdentity a, TakeIdentity b) {
    if (a.token != b.token) {
      final aPositive = a.token > 0;
      final bPositive = b.token > 0;
      if (aPositive && bPositive) return b.token.compareTo(a.token);
      final aNegative = a.token < 0;
      final bNegative = b.token < 0;
      if (aNegative && bNegative) return a.token.compareTo(b.token);
      // A deterministic namespace order keeps the sort total even when the
      // wall clock moved between namespaces (otherwise equal timestamps let
      // rows of different files disturb each other's order).
      if (aPositive != bPositive) return aPositive ? -1 : 1;
      if (aNegative != bNegative) return aNegative ? 1 : -1;
    }
    final byUpdated = b.updatedAt.compareTo(a.updatedAt);
    if (byUpdated != 0) return byUpdated;
    final byStarted = b.startedAt.compareTo(a.startedAt);
    if (byStarted != 0) return byStarted;
    return b.token.compareTo(a.token);
  }

  static bool _isNewerThan(TakeIdentity candidate, TakeIdentity? current) =>
      current == null || _compareNewestFirst(candidate, current) < 0;

  /// Newer-for-file rule: within one namespace the monotonic token decides;
  /// across App/device namespaces the wall clock is the only common signal.
  static bool _isNewerForFile(TakeIdentity candidate, TakeIdentity? current) {
    if (current == null) return true;
    if (candidate.token != current.token) {
      if (candidate.token > 0 && current.token > 0) {
        return candidate.token > current.token;
      }
      if (candidate.token < 0 && current.token < 0) {
        return candidate.token < current.token;
      }
    }
    final byUpdated = candidate.updatedAt.compareTo(current.updatedAt);
    if (byUpdated != 0) return byUpdated > 0;
    final byStarted = candidate.startedAt.compareTo(current.startedAt);
    if (byStarted != 0) return byStarted > 0;
    return candidate.token > current.token;
  }

  TakeIdentity? identityForFile(int fileId) {
    TakeIdentity? found;
    for (final take in _takes) {
      if (take.fileId != fileId) continue;
      if (_isNewerForFile(take, found)) found = take;
    }
    return found;
  }

  /// Newest App identity that may still be appended to.
  TakeIdentity? latestResumableAppTake() {
    TakeIdentity? found;
    for (final take in _takes) {
      if (!take.canResume) continue;
      if (_isNewerThan(take, found)) found = take;
    }
    return found;
  }

  /// Loads the journal. Safe to call once; repeated calls are no-ops.
  Future<void> load() async {
    if (!enabled || _loaded) {
      _loaded = true;
      return;
    }
    // Anything recorded before this load only lives in memory: `_scheduleWrite`
    // returns early while `_loaded == false`. Remember it so the merge below
    // cannot silently drop a token already issued or a take already recorded.
    final hadUnpersistedState = _revision > _writtenRevision;
    try {
      final file = await _path();
      final bak = File('${file.path}.bak');
      Map<String, dynamic>? decoded;
      Object? firstError;
      var fromBackup = false;
      for (final candidate in <File>[file, bak]) {
        try {
          if (!await candidate.exists()) continue;
          final raw = await candidate.readAsString();
          final parsed = jsonDecode(raw);
          if (parsed is! Map) {
            throw const FormatException('take identity journal is not an object');
          }
          decoded = parsed.map((key, value) => MapEntry('$key', value));
          fromBackup = candidate.path != file.path;
          break;
        } catch (error) {
          firstError ??= error;
        }
      }
      if (decoded == null) {
        // No file at all is a normal first run; a file we could not read is a
        // hard failure (never guess identities from a damaged journal).
        if (await file.exists() || await bak.exists()) {
          _loadFailed = true;
          logAppError(
            'take identity journal unreadable; resume/delete disabled',
            firstError ?? 'unknown error',
          );
          _loaded = true;
          return;
        }
        _loaded = true; // normal first run
        if (hadUnpersistedState) _scheduleLoadTimeWrite();
        return;
      }
      final version = decoded['version'];
      if (version is! num || version.toInt() != schemaVersion) {
        _loadFailed = true;
        logAppError(
          'take identity journal version unsupported; resume/delete disabled',
          'version=$version',
        );
        _loaded = true;
        return;
      }
      final issued = decoded['lastIssuedToken'];
      final device = decoded['lastDeviceToken'];
      if (issued is num && issued.toInt() > lastIssuedToken) {
        // Never lower a reservation made before the load.
        lastIssuedToken = issued.toInt();
      }
      if (device is num && device.toInt() < lastDeviceToken) {
        lastDeviceToken = device.toInt();
      }
      final rawTakes = decoded['takes'];
      final loaded = <TakeIdentity>[];
      if (rawTakes is Iterable) {
        for (final entry in rawTakes) {
          final identity = TakeIdentity.fromJson(entry);
          if (identity != null) loaded.add(identity);
        }
      }
      // Collapse duplicate rows (a `live` and a path-less `final` for the same
      // token were legal in an older build). This is in-memory and idempotent;
      // the next real write persists the folded form.
      var folded = _foldIdentities(loaded);
      if (fromBackup) {
        // `.bak` is the previous generation: the newer (damaged) main file may
        // already have finalized a take that still looks live here. A
        // non-terminal row from it must never resume/append or supply delete
        // ownership, so it loads unproven. Terminal rows are kept as loaded:
        // their evidence is in-row and marking them would weaken the delete
        // check. `preStartIds`, tokens and `exactPath` are all preserved.
        for (var i = 0; i < folded.length; i++) {
          final take = folded[i];
          if (take.isTerminal) continue;
          folded[i] = take.copyWith(identityUnproven: true);
        }
        _loadedFromBackup = true;
        debugPrint(
          '[TakeIdentity] recovered journal from .bak; non-terminal rows are '
          'unproven until rewritten',
        );
      }
      // Records made before (or during) the load are already in `_takes`; fold
      // them with the on-disk rows so the phase only moves forward and a
      // pre-load terminal take is never rolled back by a stale `live` row.
      final preLoadRows = List<TakeIdentity>.of(_takes);
      if (preLoadRows.isNotEmpty) {
        folded = _foldIdentities([...folded, ...preLoadRows]);
      }
      // A row is a reservation even when the `lastIssuedToken`/
      // `lastDeviceToken` fields were missing or damaged.
      for (final take in folded) {
        _reserveToken(take);
      }
      _takes
        ..clear()
        ..addAll(folded);
      _rebuildIndex();
      _prune();
      _loaded = true;
      if (hadUnpersistedState || _revision > _writtenRevision) {
        // Persist the merged form so a restart sees the pre-load reservation
        // and records. Kept fail-closed on the paths above: a damaged or
        // unsupported journal is never overwritten.
        _scheduleLoadTimeWrite();
      } else {
        _revision = _writtenRevision;
      }
    } catch (error, stack) {
      _loadFailed = true;
      logAppError('take identity journal load failed', error);
      debugPrint('$stack');
      _loaded = true; // fail-closed: no write is scheduled here
    }
  }

  /// Records [identity] in memory and schedules an atomic write.
  ///
  /// Memory is authoritative immediately, so a delete check that runs before
  /// the disk write settles still sees the journal entry.
  ///
  /// This is the single write entry point and it enforces the journal's
  /// semantics:
  ///
  ///  * an entry is found by its key (token 0) or by its token (a negative
  ///    `live` and a path-less `final` write for the same session share it);
  ///  * the phase only moves forward ([takePhaseRank]); a lower-phase write is
  ///    rejected as a whole, and a terminal entry only accepts a supplementary
  ///    write of the same phase (e.g. `finalized` + `exactPath`);
  ///  * conflicting file/device facts keep the existing value and mark the
  ///    identity unproven; `preStartIds` are unioned, `exactPath` is never
  ///    cleared, and a positive duration never shrinks;
  ///  * a write that changes no fact is dropped (no revision, no disk write).
  ///
  /// Returns whether anything changed (and therefore needs a flush).
  bool record(TakeIdentity identity) {
    if (!enabled) return false;
    final reservationChanged = _reserveToken(identity);
    final matches = <TakeIdentity>[
      for (final take in _takes)
        if (identity.token == 0
            ? take.key == identity.key
            : take.token == identity.token)
          take,
    ];
    TakeIdentity? existing;
    var deduped = false;
    if (matches.length == 1) {
      existing = matches.single;
    } else if (matches.length > 1) {
      // A journal written by an older build may hold several rows for one
      // token. Fold them with the load rules first, then merge this write.
      final ordered = List<TakeIdentity>.from(matches)
        ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
      var folded = ordered.first;
      for (final next in ordered.skip(1)) {
        folded = _mergeIdentities(folded, next);
      }
      existing = folded;
      deduped = true;
    }
    if (existing == null) {
      // A `live` phase is this take's own proof that it reached a live edge.
      // Normalize it on the first write; later merges may only keep it.
      final entry = identity.phase == TakePhase.live && !identity.liveObserved
          ? identity.copyWith(liveObserved: true)
          : identity;
      _takes.add(entry);
      _rebuildIndex();
      _prune();
      _revision++;
      _scheduleWrite();
      return true;
    }
    final recordKey = '${identity.token}:${identity.phase.name}';
    if (existing.isTerminal && identity.phase != existing.phase) {
      _logRejectedPhase(recordKey, existing, identity);
      return _keepFoldedDuplicates(existing, matches, deduped);
    }
    if (takePhaseRank(identity.phase) < takePhaseRank(existing.phase)) {
      _logRejectedPhase(recordKey, existing, identity);
      return _keepFoldedDuplicates(existing, matches, deduped);
    }
    final merged = _mergeIdentities(existing, identity);
    if (!deduped && _sameFacts(existing, merged)) {
      // A 50 Hz live edge writes the same facts over and over; only a real
      // transition may touch the journal.
      if (reservationChanged) {
        _revision++;
        _scheduleWrite();
        return true;
      }
      return false;
    }
    _takes.removeWhere((take) => matches.any((m) => identical(m, take)));
    _takes.add(merged);
    _rebuildIndex();
    _prune();
    _revision++;
    _scheduleWrite();
    return true;
  }

  /// Rewrites deviceSerial [from] -> [to] on every take row; returns the count
  /// changed.
  int migrateDeviceSerial({required String from, required String to}) {
    if (from.isEmpty) {
      throw ArgumentError.value(from, 'from', 'must not be empty');
    }
    if (to.isEmpty) {
      throw ArgumentError.value(to, 'to', 'must not be empty');
    }
    if (from == to) return 0;
    if (!enabled || !_loaded || _loadFailed) return 0;
    var changed = 0;
    for (var i = 0; i < _takes.length; i++) {
      final take = _takes[i];
      if (take.deviceSerial != from) continue;
      _takes[i] = take.copyWith(deviceSerial: to);
      changed++;
    }
    if (changed == 0) return 0;
    _rebuildIndex();
    _revision++;
    _scheduleWrite();
    return changed;
  }

  /// Rolls a committed `stopping` App identity back to the pre-stop phase
  /// after the App stop write failed.
  ///
  /// Normal writes stay monotonic ([record] still rejects every lower phase).
  /// This controlled exception is limited to the exact `stopping -> paused`
  /// or `stopping -> live` rollback for a failed `0x18/82 00`, so a concurrent
  /// resume/stop failure cannot leave the journal parked at `stopping` with no
  /// stop actually in flight.
  bool rollbackFailedStop(TakeIdentity identity) {
    if (!enabled) return false;
    if (identity.token <= 0 ||
        identity.owner != TakeOwner.app ||
        (identity.phase != TakePhase.paused &&
            identity.phase != TakePhase.live)) {
      return record(identity);
    }
    final matches = <TakeIdentity>[
      for (final take in _takes)
        if (take.token == identity.token) take,
    ];
    if (matches.isEmpty) return record(identity);
    TakeIdentity existing;
    var deduped = false;
    if (matches.length == 1) {
      existing = matches.single;
    } else {
      final ordered = List<TakeIdentity>.from(matches)
        ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
      var folded = ordered.first;
      for (final next in ordered.skip(1)) {
        folded = _mergeIdentities(folded, next);
      }
      existing = folded;
      deduped = true;
    }
    if (existing.owner != TakeOwner.app ||
        existing.phase != TakePhase.stopping) {
      return record(identity);
    }
    final reservationChanged = _reserveToken(identity);
    final merged = _mergeIdentities(existing, identity);
    final rolled = merged.copyWith(phase: identity.phase);
    if (!deduped && _sameFacts(existing, rolled)) {
      if (reservationChanged) {
        _revision++;
        _scheduleWrite();
        return true;
      }
      return false;
    }
    _takes.removeWhere((take) => matches.any((m) => identical(m, take)));
    _takes.add(rolled);
    _rebuildIndex();
    _prune();
    _revision++;
    _scheduleWrite();
    return true;
  }

  /// Whether [fileId] appears in any entry's pre-start inventory.
  ///
  /// A file id that existed before an App start can never belong to that take,
  /// even when the entry that recorded it is no longer resumable or the
  /// current write has no pre-start snapshot of its own.
  bool wasPreStartId(int fileId) {
    for (final take in _takes) {
      if (take.preStartIds.contains(fileId)) return true;
    }
    return false;
  }

  /// Folds journal rows that name the same session into one entry.
  ///
  /// Rows are ordered by `updatedAt` ascending; [_mergeIdentities]' phase rule
  /// then keeps the highest rank (ties keep the newer row) while every other
  /// fact is unioned. Token 0 rows are keyed by their preparing key,
  /// positive/negative tokens by the token itself.
  List<TakeIdentity> _foldIdentities(List<TakeIdentity> rows) {
    final buckets = <String, List<TakeIdentity>>{};
    for (final identity in rows) {
      final bucket = identity.token == 0
          ? 'key:${identity.key}'
          : 'token:${identity.token}';
      buckets.putIfAbsent(bucket, () => <TakeIdentity>[]).add(identity);
    }
    final folded = <TakeIdentity>[];
    for (final group in buckets.values) {
      if (group.length == 1) {
        folded.add(group.single);
        continue;
      }
      final ordered = List<TakeIdentity>.from(group)
        ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
      var merged = ordered.first;
      for (final next in ordered.skip(1)) {
        merged = _mergeIdentities(merged, next);
      }
      folded.add(merged);
    }
    return folded;
  }

  bool _reserveToken(TakeIdentity identity) {
    var changed = false;
    if (identity.token > 0 && identity.token > lastIssuedToken) {
      lastIssuedToken = identity.token;
      changed = true;
    }
    if (identity.token < 0 && identity.token < lastDeviceToken) {
      lastDeviceToken = identity.token;
      changed = true;
    }
    return changed;
  }

  /// Persists a de-duplication even when the incoming phase was rejected.
  bool _keepFoldedDuplicates(
    TakeIdentity existing,
    List<TakeIdentity> matches,
    bool deduped,
  ) {
    if (!deduped) return false;
    _takes.removeWhere((take) => matches.any((m) => identical(m, take)));
    _takes.add(existing);
    _rebuildIndex();
    _prune();
    _revision++;
    _scheduleWrite();
    return true;
  }

  void _logRejectedPhase(
    String recordKey,
    TakeIdentity existing,
    TakeIdentity incoming,
  ) {
    if (!_rejectedPhaseLog.add(recordKey)) return;
    logAppError(
      'take identity phase write rejected',
      'token=${incoming.token} incoming=${incoming.phase.name} '
          'current=${existing.phase.name}',
    );
  }

  /// Merges [incoming] facts into [existing].
  ///
  /// Identity-defining fields (token/owner/startedAt) always come from
  /// [existing]; the phase takes the higher rank (ties keep the incoming one,
  /// which is the newer write), so this never moves a take backwards.
  TakeIdentity _mergeIdentities(
    TakeIdentity existing,
    TakeIdentity incoming,
  ) {
    var fileId = existing.fileId;
    var deviceSerial = existing.deviceSerial;
    var unproven = existing.identityUnproven || incoming.identityUnproven;
    if (fileId == null) {
      fileId = incoming.fileId;
    } else if (incoming.fileId != null && incoming.fileId != fileId) {
      // Keep the first binding; a second one means the take/file boundary is
      // no longer provable.
      unproven = true;
    }
    if (deviceSerial == null) {
      deviceSerial = incoming.deviceSerial;
    } else if (incoming.deviceSerial != null &&
        incoming.deviceSerial != deviceSerial) {
      unproven = true;
    }
    final preStartIds = <int>{
      ...existing.preStartIds,
      ...incoming.preStartIds,
    };
    if (fileId != null && fileId > 0 && preStartIds.contains(fileId)) {
      unproven = true;
    }
    final phase =
        takePhaseRank(incoming.phase) >= takePhaseRank(existing.phase)
        ? incoming.phase
        : existing.phase;
    // "This take reached live" is monotonic, like a high-water mark: once any
    // row for the session observed a live edge it can never be lost. A lower
    // phase write is rejected before this merge, so a late `live` after
    // `paused` cannot retroactively prove a pre-live pause.
    final liveObserved =
        existing.liveObserved ||
        incoming.liveObserved ||
        phase == TakePhase.live;
    final updatedAt = incoming.updatedAt.isAfter(existing.updatedAt)
        ? incoming.updatedAt
        : existing.updatedAt;
    return existing.copyWith(
      phase: phase,
      updatedAt: updatedAt,
      fileId: fileId,
      deviceSerial: deviceSerial,
      transportDurationMs: _mergeDuration(
        existing.transportDurationMs,
        incoming.transportDurationMs,
      ),
      preStartIds: preStartIds,
      exactPath: existing.exactPath ?? incoming.exactPath,
      fileIdWasPreExisting:
          existing.fileIdWasPreExisting || incoming.fileIdWasPreExisting,
      liveObserved: liveObserved,
      identityUnproven: unproven,
    );
  }

  /// Keeps the larger *known* (`> 0`) duration; unknown values never replace
  /// a known one (a missing list field parses as 0), and two unknown values
  /// stay `null` so a legacy zero/non-positive value cannot survive a merge.
  static int? _mergeDuration(int? existing, int? incoming) {
    final a = existing != null && existing > 0 ? existing : null;
    final b = incoming != null && incoming > 0 ? incoming : null;
    if (a != null && b != null) return a >= b ? a : b;
    return a ?? b;
  }

  /// Fact equality, deliberately ignoring [TakeIdentity.updatedAt]: an
  /// unchanged entry must not be rewritten just because time passed.
  static bool _sameFacts(TakeIdentity a, TakeIdentity b) =>
      a.token == b.token &&
      a.fileId == b.fileId &&
      a.owner == b.owner &&
      a.phase == b.phase &&
      a.startedAt == b.startedAt &&
      a.deviceSerial == b.deviceSerial &&
      a.transportDurationMs == b.transportDurationMs &&
      setEquals(a.preStartIds, b.preStartIds) &&
      a.exactPath == b.exactPath &&
      a.fileIdWasPreExisting == b.fileIdWasPreExisting &&
      a.liveObserved == b.liveObserved &&
      a.identityUnproven == b.identityUnproven;

  /// Monotonic App token reservation. Persisted so a restart cannot re-issue
  /// the same token after a clock rollback.
  void noteIssuedToken(int token) {
    if (!enabled) return;
    if (token <= lastIssuedToken) return;
    lastIssuedToken = token;
    _revision++;
    _scheduleWrite();
  }

  /// Negative device/background token reservation.
  void noteDeviceToken(int token) {
    if (!enabled) return;
    if (token >= lastDeviceToken) return;
    lastDeviceToken = token;
    _revision++;
    _scheduleWrite();
  }

  /// Marks every App take except [exceptToken] as superseded.
  void supersedeOtherAppTakes({required int exceptToken, DateTime? now}) {
    if (!enabled) return;
    final stamp = now ?? DateTime.now();
    var changed = false;
    for (var i = 0; i < _takes.length; i++) {
      final take = _takes[i];
      if (take.owner != TakeOwner.app) continue;
      if (take.token == exceptToken) continue;
      if (take.isTerminal) continue;
      _takes[i] = take.copyWith(
        phase: TakePhase.superseded,
        updatedAt: stamp,
      );
      changed = true;
    }
    // With no row changed, `_fileIndex` is already in sync with `_takes`: the
    // index is only maintained through `_rebuildIndex()` at each mutation of
    // `_takes` (add, merge, dedup, prune). Skipping the refresh here avoids a
    // full serialise, `.bak` copy, fsync and rename for a no-op supersede.
    if (!changed) return;
    _rebuildIndex();
    _revision++;
    _scheduleWrite();
  }

  /// Waits until every change recorded so far is on disk (or failed).
  Future<void> flush() async {
    if (!enabled) return;
    while (true) {
      final scheduled = _writing || _dirty;
      await _writeChain;
      if (!scheduled && !_writing && !_dirty) return;
      if (_writtenRevision >= _revision) return;
    }
  }

  /// Flushes and detaches this store from the process-wide drain set.
  Future<void> close() async {
    await flush();
    _active.remove(this);
  }

  /// Test hook: drains every live store (used by `app_test_root.dart`).
  static Future<void> debugDrainPendingWrites() async {
    for (final store in _active.toList()) {
      try {
        await store.flush().timeout(const Duration(seconds: 2));
      } catch (_) {
        // A late/failed write must never fail a test teardown.
      }
    }
  }

  Future<File> _path() async {
    final injected = debugFile ?? debugFileOverride;
    if (injected != null) return injected;
    return debugFile = await AppPaths.supportFile('take_identity.json');
  }

  /// Persists the merged form (load-time normalisation and/or pre-load records).
  void _scheduleLoadTimeWrite() {
    _revision = _writtenRevision + 1;
    _scheduleWrite();
  }

  void _scheduleWrite() {
    if (!enabled || !_loaded) return;
    if (_writing) {
      _dirty = true;
      return;
    }
    _writing = true;
    _writeChain = _writeChain.then((_) async {
      do {
        _dirty = false;
        final revision = _revision;
        await _writeOnce(revision);
        if (_revision != revision) _dirty = true;
      } while (_dirty);
      _writing = false;
    }).catchError((Object error, StackTrace stack) {
      _writing = false;
      logAppError('take identity journal write failed', error);
      debugPrint('$stack');
    });
  }

  Future<void> _writeOnce(int revision) async {
    final tokens = <int>{
      for (final take in _takes)
        if (take.token != 0) take.token,
    };
    if (tokens.isEmpty && _takes.isEmpty) tokens.addAll(_failedTokens);
    try {
      final file = await _path();
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode(_toJson()), flush: true);
      if (!_loadedFromBackup && await file.exists()) {
        try {
          await file.copy('${file.path}.bak');
        } catch (_) {
          // The .bak is a recovery aid; losing it must not block a valid write.
        }
      }
      await temp.rename(file.path);
      if (_loadedFromBackup) {
        // The main file we recovered from was damaged; copying it to `.bak`
        // above would have destroyed the only good generation. The committed
        // main is now the newest valid state, so it becomes the backup. If this
        // copy fails the flag stays set and the old `.bak` is kept.
        try {
          await file.copy('${file.path}.bak');
          _loadedFromBackup = false;
        } catch (_) {
          // Retried by the next write; a committed journal is never blocked.
        }
      }
      _committedWrites++;
      _failedTokens.removeAll(tokens);
      _writtenRevision = revision;
    } catch (error, stack) {
      _failedTokens.addAll(tokens);
      logAppError('take identity journal write failed', error);
      debugPrint('$stack');
    }
  }

  Map<String, dynamic> _toJson() => <String, dynamic>{
    'version': schemaVersion,
    'lastIssuedToken': lastIssuedToken,
    'lastDeviceToken': lastDeviceToken,
    'updatedAt': DateTime.now().toIso8601String(),
    'takes': [for (final take in _sortedNewestFirst()) take.toJson()],
    'fileIndex': <String, dynamic>{
      for (final entry in _fileIndex.entries) '${entry.key}': entry.value,
    },
  };

  List<TakeIdentity> _sortedNewestFirst() {
    final sorted = List<TakeIdentity>.from(_takes)
      ..sort(_compareNewestFirst);
    return sorted;
  }

  void _rebuildIndex() {
    _fileIndex.clear();
    for (final take in _sortedNewestFirst()) {
      final fileId = take.fileId;
      if (fileId == null || fileId <= 0) continue;
      _fileIndex.putIfAbsent(fileId, () => take.token);
    }
  }

  void _prune() {
    // Keep only the newest preparing entry: a crashed preparation must not
    // accumulate forever.
    final preparing = _sortedNewestFirst()
        .where((take) => take.phase == TakePhase.preparing)
        .toList();
    if (preparing.length > maxPreparingEntries) {
      final drop = preparing.skip(maxPreparingEntries).toSet();
      _takes.removeWhere((take) => drop.contains(take));
    }
    if (_takes.length <= maxTakes) return;
    final oldestFirst = List<TakeIdentity>.from(_takes)
      ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    for (final take in oldestFirst) {
      if (_takes.length <= maxTakes) break;
      if (take.isTerminal ||
          take.phase == TakePhase.preparing ||
          take.phase == TakePhase.superseded) {
        _takes.remove(take);
      }
    }
    for (final take in oldestFirst) {
      if (_takes.length <= maxTakes) break;
      if (take.owner != TakeOwner.app || take.isTerminal) {
        _takes.remove(take);
      }
    }
    while (_takes.length > maxTakes) {
      _takes.remove(oldestFirst.firstWhere(_takes.contains));
    }
    _rebuildIndex();
  }
}
