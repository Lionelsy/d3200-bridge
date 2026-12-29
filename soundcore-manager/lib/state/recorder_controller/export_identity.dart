part of '../recorder_controller.dart';

/// Result of the I/O-free ownership check used by the bounded read path and
/// the reconcile's memory verdict.
enum _LocalFactsOwnership { owned, notOwned, needsDisk }

/// Remembered outcome of one content fingerprint: the bytes described by
/// `(length, mtimeUs)` either matched or definitely did not match [record]'s
/// sample digest when the file was last read.
///
/// The proof holds only for that record instance and those facts. A replaced
/// record or a changed file misses it and asks the disk again.
class _LocalOwnershipProof {
  const _LocalOwnershipProof({
    required this.record,
    required this.length,
    required this.mtimeUs,
    required this.owned,
  });

  final ExportProvenanceRecord record;
  final int length;
  final int mtimeUs;
  final bool owned;
}

/// Export provenance wiring shared by ownership, catalogue preference, the
/// verified-download record and the live-take records.
extension _RecorderControllerExportIdentity on RecorderController {
  /// Known recorder identities: the active / last-known device of this session
  /// plus every device id recorded in the provenance index. Inventory scans
  /// never contribute.
  Set<String> _knownExportDeviceIds() => <String>{
    if (activeDevice != null) _ownershipIdFor(activeDevice!)!,
    if (lastKnownDevice != null) _ownershipIdFor(lastKnownDevice!)!,
    ..._exportProvenance.knownDeviceIds,
  };

  /// Drops cached ownership proofs and read verdicts after records of
  /// [from] moved to their canonical owner: replacement records are new
  /// instances and a stale proof could pin `notOwned` or a sticky
  /// `unknown`.
  void _invalidateOwnershipAfterMigration(String from) {
    _localOwnershipProofs.removeWhere(
      (_, proof) => proof.record.deviceId == from,
    );
    _localFactsReadVerdicts.clear();
    _localFactsReadStatusByKey.clear();
  }

  ExportFileRole? _exportRoleForPath(String path) {
    if (path.endsWith('.wav')) return ExportFileRole.wav;
    if (path.endsWith('.opus')) return ExportFileRole.opus;
    if (path.endsWith('.opus.bin')) return ExportFileRole.raw;
    return null;
  }

  /// Whether an unrecorded file may be attributed to a device at all. A
  /// failed or unfinished load fails closed: the file stays evidence for no
  /// device instead of being guessed.
  bool _exportIndexSettledForAdoption() {
    if (_exportProvenance.loadFailed) return false;
    if (_exportProvenance.enabled && !_exportProvenance.isLoaded) return false;
    if (!_persistedDeviceSettled) return false;
    return true;
  }

  /// Adopts the unrecorded file at [path] as a legacy record of the current
  /// device, but only while that device is the only known device.
  ///
  /// [knownDeviceIds], when supplied, is the known-device set the caller
  /// already computed for the current batch slice. Returns whether the file
  /// is now owned by the current device.
  bool _tryAdoptLegacyExport(
    String path,
    _LocalFileFacts facts, {
    Set<String>? knownDeviceIds,
  }) {
    // The path a live take is still writing belongs to that take: it is never
    // an upgraded legacy file, and adopting it with the legacy identity 0
    // would hide the take's own identity and source version from derivative
    // ranking. The live record is created by [_syncLiveExportRecord] before
    // the state moves on; a finished take whose state lingers (inactive, no
    // live record) no longer owns its path. A resumable pause final keeps the
    // claim because the same take may still append.
    final live = realtimeState;
    final livePath = live.path;
    if (livePath != null &&
        (live.active || live.finalizeReason == 'recording_paused') &&
        _localFactsKey(livePath) == _localFactsKey(path)) {
      return false;
    }
    final deviceId = _currentOwnershipId;
    if (deviceId == null) return false;
    if (!_exportIndexSettledForAdoption()) return false;
    final known = knownDeviceIds ?? _knownExportDeviceIds();
    if (known.length != 1 || !known.contains(deviceId)) return false;
    final fileId = ExportCatalog.fileIdFromPath(path);
    final role = _exportRoleForPath(path);
    if (fileId == null || role == null) return false;
    // A symbolic link (or any file that cannot be fingerprinted) is never
    // adopted; fail closed and leave it unrecorded.
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: facts.length,
    );
    if (fingerprint == null) return false;
    try {
      _exportProvenance.adoptLegacy(
        path: path,
        fileId: fileId,
        role: role,
        deviceId: deviceId,
        bytes: facts.length,
        modifiedUs: fingerprint.modifiedUs,
        changedUs: fingerprint.changedUs,
        sampleDigest: fingerprint.sampleDigest,
      );
    } on ArgumentError {
      return false;
    }
    return true;
  }

  /// Whether [record] is the live record of the take currently streaming
  /// into [path]. Null tokens are identified through the per-path epoch map,
  /// never by comparing null with null.
  bool _isActiveLiveRecordForPath(
    ExportProvenanceRecord record,
    String path,
  ) {
    final active = realtimeState;
    if (!active.active || active.path != path) return false;
    if (record.origin != ExportOrigin.live) return false;
    if (active.fileId != null && active.fileId != record.fileId) return false;
    if (record.liveToken != active.takeToken) return false;
    return _liveRecordEpochs[path] ==
        _realtime.freshOpenEpochForFile(record.fileId);
  }

  /// Whether the bytes on disk still match [record]; a record that no longer
  /// matches its file is not evidence of anything.
  bool _provenanceRecordMatchesDisk(
    ExportProvenanceRecord record,
    String path,
    _LocalFileFacts facts,
  ) => _matchRecordToDisk(record, path, facts).matches;

  /// [_provenanceRecordMatchesDisk] with one more bit: whether the disk
  /// settled the answer for the file as it is now. It did not while the live
  /// take may still change it, nor for a file of the recorded length that
  /// could not be fingerprinted; such an answer is taken again next time.
  ({bool matches, bool definite}) _matchRecordToDisk(
    ExportProvenanceRecord record,
    String path,
    _LocalFileFacts facts,
  ) {
    if (facts.length == record.bytes && facts.mtimeUs == record.modifiedUs) {
      return (matches: true, definite: true);
    }
    if (_isActiveLiveRecordForPath(record, path)) {
      final active = realtimeState;
      final uncheckpointed = record.modifiedUs == 0 && record.changedUs == 0;
      if (uncheckpointed && facts.length <= active.bytesReceived) {
        return (matches: true, definite: false);
      }
      if (facts.length > record.bytes &&
          facts.length <= active.bytesReceived) {
        return (matches: true, definite: false);
      }
    }
    // An uncheckpointed record has no digest to match outside the live branch.
    if (record.sampleDigest.isEmpty) return (matches: false, definite: true);
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: record.bytes,
    );
    if (fingerprint == null) {
      // A file of another length than its record is never the recorded bytes.
      // One of the recorded length that could not be read may still be.
      return (matches: false, definite: facts.length != record.bytes);
    }
    return (
      matches: fingerprint.sampleDigest == record.sampleDigest,
      definite: true,
    );
  }

  /// Ownership in memory: mirrors [_exportOwnedByCurrentDevice] without any
  /// I/O (no fingerprint, no adoption). Returns [needsDisk] where only the
  /// content fingerprint or a legacy adoption can decide, unless that
  /// fingerprint was already taken and remembered for the same record and
  /// the same facts.
  _LocalFactsOwnership _ownershipInMemory(String key, _LocalFileFacts facts) {
    final currentDevice = _currentOwnershipId;
    if (currentDevice == null) return _LocalFactsOwnership.owned;
    final record = _exportProvenance.recordForKey(key);
    if (record == null) {
      if (!_exportIndexSettledForAdoption()) {
        return _LocalFactsOwnership.notOwned;
      }
      final known = _knownExportDeviceIds();
      if (known.length != 1 || !known.contains(currentDevice)) {
        return _LocalFactsOwnership.notOwned;
      }
      return _LocalFactsOwnership.needsDisk;
    }
    if (record.deviceId == null || record.deviceId != currentDevice) {
      return _LocalFactsOwnership.notOwned;
    }
    if (facts.length == record.bytes && facts.mtimeUs == record.modifiedUs) {
      return _LocalFactsOwnership.owned;
    }
    if (_activeLiveOwnedInMemory(key, record, facts)) {
      return _LocalFactsOwnership.owned;
    }
    if (record.sampleDigest.isEmpty) return _LocalFactsOwnership.notOwned;
    final proof = _localOwnershipProofs[key];
    if (proof != null &&
        identical(proof.record, record) &&
        proof.length == facts.length &&
        proof.mtimeUs == facts.mtimeUs) {
      return proof.owned
          ? _LocalFactsOwnership.owned
          : _LocalFactsOwnership.notOwned;
    }
    return _LocalFactsOwnership.needsDisk;
  }

  /// In-memory mirror of the active-live branch of
  /// [_provenanceRecordMatchesDisk] (uncheckpointed / growth of the take that
  /// is streaming into this path right now).
  bool _activeLiveOwnedInMemory(
    String key,
    ExportProvenanceRecord record,
    _LocalFileFacts facts,
  ) {
    final active = realtimeState;
    if (!active.active) return false;
    final activePath = active.path;
    if (activePath == null) return false;
    if (_localFactsKey(activePath) != key) return false;
    if (record.origin != ExportOrigin.live) return false;
    if (active.fileId != null && active.fileId != record.fileId) return false;
    if (record.liveToken != active.takeToken) return false;
    final epoch =
        _liveRecordEpochs[activePath] ?? _liveRecordEpochs[key];
    if (epoch != _realtime.freshOpenEpochForFile(record.fileId)) return false;
    final uncheckpointed = record.modifiedUs == 0 && record.changedUs == 0;
    if (uncheckpointed && facts.length <= active.bytesReceived) return true;
    if (facts.length > record.bytes &&
        facts.length <= active.bytesReceived) {
      return true;
    }
    return false;
  }

  _LocalFileFacts _factsFromFingerprint(
    String path,
    LocalFileFingerprint fingerprint,
  ) {
    final base = p.basename(path);
    return _LocalFileFacts(
      length: fingerprint.length,
      mtimeUs: fingerprint.modifiedUs,
      mtimeMs: fingerprint.modifiedUs ~/ 1000,
      wavDurationMs: base.endsWith('.wav')
          ? _readWavDurationMsSync(path, fingerprint.length)
          : null,
      wavHeaderReadAt: _now(),
    );
  }

  /// Fresh ownership check for a bounded verification or a background pass,
  /// remembered for as long as the same record describes the same bytes.
  ///
  /// A record and a file that differ only in mtime (a library copied without
  /// preserving timestamps, a restored backup) would otherwise need a
  /// fingerprint on every read, and past one read's verification budget such
  /// rows could never be decided. The outcome is tied to the record instance
  /// and to length+mtime, so a replaced record or a changed file is
  /// fingerprinted again. Only an answer the disk settled is remembered: a
  /// digest match or mismatch, or a file of another length than its record.
  /// A file of the recorded length that could not be read is asked again next
  /// time.
  bool _checkLocalOwnershipRemembering(
    String path,
    String key,
    _LocalFileFacts facts,
  ) {
    _localOwnershipCheckCount++;
    // With no active recorder the check binds the copy to no device and says
    // nothing about a later one.
    final currentDevice = _currentOwnershipId;
    if (currentDevice == null) return _exportOwnedByCurrentDevice(path, facts);
    // The path a live take is writing is owned, or not, by the live record
    // alone: that verdict follows the take state and is never remembered.
    final livePath = realtimeState.path;
    if (livePath != null && _localFactsKey(livePath) == key) {
      return _exportOwnedByCurrentDevice(path, facts);
    }
    // An unrecorded file is left to the legacy adoption, which reads the file
    // itself; a record it writes then matches the file by length and mtime,
    // so either way there is nothing to remember.
    final record = _exportProvenance.recordFor(path);
    if (record == null) return _exportOwnedByCurrentDevice(path, facts);
    // Another recorder's record is never this recorder's copy. That is
    // decided by the record alone, and it is not remembered: a proof would
    // outlive a later switch to the recorder that owns the record.
    if (record.deviceId == null || record.deviceId != currentDevice) {
      return false;
    }
    final match = _matchRecordToDisk(record, path, facts);
    // Facts that match the record are decided by memory on every read and a
    // record without a digest is refused by memory: neither needs a proof.
    final byFacts =
        facts.length == record.bytes && facts.mtimeUs == record.modifiedUs;
    if (match.definite && !byFacts && record.sampleDigest.isNotEmpty) {
      _localOwnershipProofs[key] = _LocalOwnershipProof(
        record: record,
        length: facts.length,
        mtimeUs: facts.mtimeUs,
        owned: match.matches,
      );
    }
    return match.matches;
  }

  /// Fingerprints, off the read path, the recorded paths whose record can
  /// only be matched to the file by content, remembering each outcome.
  ///
  /// The catalogue load and every reconciliation pass call this, so such rows
  /// are decided before the list is shown instead of depending on one read's
  /// verification budget. Only a row that is exact for [inventory] and still
  /// undecided in memory costs a fingerprint; a proven row costs a few map
  /// lookups. Unrecorded files are left to the legacy adoption. Yields every
  /// [_localFactsScanYieldEntries] fingerprints and stops when [stopped]
  /// reports the pass abandoned.
  Future<void> _proveRecordedOwnership(
    Iterable<String> paths,
    _LocalFileFacts? Function(String key) factsFor,
    Map<int, OfflineFileEntry> inventory, {
    required bool Function() stopped,
  }) async {
    if (_currentOwnershipId == null) return;
    var fingerprints = 0;
    for (final path in paths) {
      final lookup = _localFactsPathOf(path);
      final facts = factsFor(lookup.key);
      if (facts == null) continue;
      final id = lookup.id;
      final file = id == null ? null : inventory[id];
      if (file == null ||
          !_factsMatchLocalFile(facts, file, lookup.base) ||
          _exportProvenance.recordForKey(lookup.key) == null ||
          _ownershipInMemory(lookup.key, facts) !=
              _LocalFactsOwnership.needsDisk) {
        continue;
      }
      if (stopped()) return;
      _checkLocalOwnershipRemembering(lookup.key, lookup.key, facts);
      if (++fingerprints %
              RecorderController._localFactsScanYieldEntries ==
          0) {
        await Future<void>.delayed(Duration.zero);
        if (stopped()) return;
      }
    }
  }

  /// Inventory entries by file id, first one winning, for the manifest side
  /// of an exactness check.
  Map<int, OfflineFileEntry> _localFactsInventory() {
    final inventory = <int, OfflineFileEntry>{};
    for (final file in files) {
      inventory.putIfAbsent(file.fileId, () => file);
    }
    return inventory;
  }

  /// Ownership: whether [path] is evidence of a local copy owned by [owner].
  ///
  /// [owner] null means nothing is bound and ownership is accepted;
  /// otherwise the provenance record must belong to exactly [owner] and
  /// match the disk. Unrecorded files are only attributed through legacy
  /// adoption to the current owner while the index and the persisted device
  /// are settled.
  bool _exportOwnedByOwner(String path, _LocalFileFacts facts, String? owner) {
    if (owner == null) return true;
    final record = _exportProvenance.recordFor(path);
    if (record != null) {
      // A record without a device is evidence for no device at all.
      if (record.deviceId == null) return false;
      // Another device's copy is never this device's copy.
      if (record.deviceId != owner) return false;
      return _provenanceRecordMatchesDisk(record, path, facts);
    }
    // An unrecorded file is only attributed when the index and the
    // persisted device are settled: fail closed.
    return _exportIndexSettledForAdoption() &&
        owner == _currentOwnershipId &&
        _tryAdoptLegacyExport(path, facts);
  }

  /// Ownership: whether [path] is evidence of a local copy of the current
  /// device's file.
  bool _exportOwnedByCurrentDevice(String path, _LocalFileFacts facts) =>
      _exportOwnedByOwner(path, facts, _currentOwnershipId);

  /// Rank: a stale recorded WAV drops to 0 so the recorded `.opus` of its
  /// identity wins; every other record ranks by its identity; unrecorded
  /// paths tie at 0 where the historical preference decides.
  int _exportPathRank(String path) {
    final record = _exportProvenance.recordFor(path);
    if (record == null) return 0;
    if (record.role == ExportFileRole.wav && record.identity >= 1) {
      final current = _exportProvenance
          .recordsForFileId(record.fileId)
          .any(
            (other) =>
                other.role == ExportFileRole.opus &&
                other.identity == record.identity &&
                other.sourceVersion == record.sourceVersion &&
                other.sourceBytes == record.sourceBytes,
          );
      if (!current) return 0;
    }
    return record.identity;
  }

  /// Moves the id-keyed transcript state to the best surviving old path, then
  /// clears the id-keyed maps and the id's metadata and translation.
  ///
  /// A new identity makes the id-keyed keys describe new bytes; they cannot be
  /// addressed per path under the id-keyed scheme, so they are removed and
  /// tombstoned while the startup merge is still pending. Returns whether any
  /// in-memory transcript state changed.
  bool _evacuateIdKeyedTranscriptState(int id, String? evacuationPath) {
    var changed = false;
    if (evacuationPath != null) {
      final text = transcriptsByFileId[id];
      if (text != null &&
          text.isNotEmpty &&
          !transcriptsByPath.containsKey(evacuationPath)) {
        transcriptsByPath[evacuationPath] = text;
        changed = true;
      }
      final segments = transcriptSegmentsByFileId[id];
      if (segments != null &&
          segments.isNotEmpty &&
          !transcriptSegmentsByPath.containsKey(evacuationPath)) {
        transcriptSegmentsByPath[evacuationPath] = segments;
        changed = true;
      }
      final aliases = speakerAliasesByFileId[id];
      if (aliases != null &&
          aliases.isNotEmpty &&
          !speakerAliasesByPath.containsKey(evacuationPath)) {
        speakerAliasesByPath[evacuationPath] = aliases;
        changed = true;
      }
    }
    if (transcriptsByFileId.remove(id) != null) changed = true;
    if (transcriptSegmentsByFileId.remove(id) != null) changed = true;
    if (speakerAliasesByFileId.remove(id) != null) changed = true;
    final key = 'file:$id';
    if (_transcriptMetadata.remove(key) != null) changed = true;
    if (_recordingTranslations.remove(key) != null) changed = true;
    if (_transcriptsLoadPending) {
      _tombstoneTranscriptFileId(id);
      changed = true;
    }
    return changed;
  }

  /// The controller side of the shared publish entry: runs synchronously in
  /// the commit turn after the target rename and its provenance record.
  ///
  /// Path-keyed state follows the bytes the publisher moved to quarantine;
  /// when a new identity takes the id, the id-keyed transcript moves to the
  /// preserved or best surviving old path and the id-keyed maps, metadata and
  /// translation are cleared. The catalogue is then reconciled with rank and,
  /// when transcript state changed, persisted best effort. Never notifies.
  void _onExportPublished(ExportPublishEvent event) {
    final id = event.fileId;
    final targetPath = event.targetPath;
    var changed = false;

    final movedPairs = <({String oldPath, String preserved})>[
      if (event.oldTargetMoved && event.preservedTargetPath != null)
        (oldPath: event.oldTargetPath!, preserved: event.preservedTargetPath!),
      if (event.oldWavPath != null && event.preservedWavPath != null)
        (oldPath: event.oldWavPath!, preserved: event.preservedWavPath!),
    ];
    final movedOldPaths = <String>{for (final pair in movedPairs) pair.oldPath};
    final preCatalogue = exportedPaths.toList();

    // Path-keyed state follows the preserved bytes.
    final restoredDurations = <String, Duration>{};
    for (final pair in movedPairs) {
      final oldPath = pair.oldPath;
      final preserved = pair.preserved;
      final text = transcriptsByPath.remove(oldPath);
      if (text != null) {
        transcriptsByPath[preserved] = text;
        changed = true;
      }
      final segments = transcriptSegmentsByPath.remove(oldPath);
      if (segments != null) {
        transcriptSegmentsByPath[preserved] = segments;
        changed = true;
      }
      final aliases = speakerAliasesByPath.remove(oldPath);
      if (aliases != null) {
        speakerAliasesByPath[preserved] = aliases;
        changed = true;
      }
      final duration = _localDurations.remove(oldPath);
      if (duration != null) {
        _localDurations[preserved] = duration;
        restoredDurations[preserved] = duration;
      }
      _localFactsPreciseMove(oldPath, preserved);
      final epoch = _wavArtifactEpochs.remove(oldPath);
      if (epoch != null) _wavArtifactEpochs[preserved] = epoch;
      for (final session in _recordingSessions.values) {
        if (session.path == oldPath) {
          session.path = preserved;
          changed = true;
        }
      }
      if (_transcriptsLoadPending) {
        _recordTranscriptRename(oldPath, preserved);
        changed = true;
      }
      _preservedExportPaths.add(preserved);
    }

    // A new identity takes over the id's keyed state.
    final oldRecord = event.oldRecord;
    final identityCreated =
        event.identity >= 1 &&
        (oldRecord == null || oldRecord.identity != event.identity);
    if (identityCreated) {
      var evacuationPath = event.preservedTargetPath ?? event.preservedWavPath;
      if (evacuationPath == null) {
        final previousIdentity = oldRecord?.identity ?? 0;
        String? preferred;
        String? first;
        for (final path in preCatalogue) {
          if (path == targetPath || movedOldPaths.contains(path)) continue;
          if (ExportCatalog.fileIdFromPath(path) != id) continue;
          first ??= path;
          if (_exportIdentityOfPath(path) == previousIdentity) {
            preferred = path;
            break;
          }
        }
        evacuationPath = preferred ?? first;
      }
      if (_evacuateIdKeyedTranscriptState(id, evacuationPath)) changed = true;
      // A moved old path is already re-keyed to its preserved copy by
      // `_recordTranscriptRename`. Tombstoning it here would make the
      // pending-load merge skip its saved state before the rename is applied
      // and drop the preserved recording's transcript for good.
    }

    // Reconcile the catalogue with rank; moved paths leave, the new target
    // enters and ranks above a surviving old recording.
    final next = <String>[
      for (final path in exportedPaths)
        if (!movedOldPaths.contains(path)) path,
    ];
    if (!next.contains(targetPath)) next.add(targetPath);
    _replaceExportedPaths(next);
    final previousCatalogueKeys = <String>{
      for (final path in preCatalogue) _localFactsKey(path),
    };
    if (previousCatalogueKeys.contains(_localFactsKey(targetPath))) {
      _localFactsPreciseRecordFile(targetPath);
    }
    _localFactsPreciseRefreshDirs(<String>{
      p.dirname(_localFactsKey(targetPath)),
      for (final pair in movedPairs) p.dirname(_localFactsKey(pair.oldPath)),
    });
    for (final entry in restoredDurations.entries) {
      _localDurations[entry.key] = entry.value;
    }

    // Persist the transcript bookkeeping best effort.
    if (changed) unawaited(_persistTranscripts());
  }

  /// Records what an offline transport verified after it returned [path].
  ///
  /// When the shared publisher already recorded the same owner and bytes, its
  /// identity/version decision (fragment repair `v++`, identical replacement,
  /// a deviceId-null record) is kept. Otherwise — a transport seam that wrote
  /// the file itself, or a path that never passed the publisher — the id's
  /// old transcript state is evacuated to the best surviving catalogue path
  /// and a new identity is minted for the pulling device (null when none was
  /// known).
  ///
  /// [device] pins the record to the recorder that owned the transport; the
  /// active recorder can switch while a background pass is in flight. When
  /// omitted the current active device is used.
  void _recordVerifiedDownload(
    String path,
    ExportOrigin origin, {
    int? expectedBytes,
    ({String? id})? device,
  }) {
    final role = _exportRoleForPath(path);
    if (role == null || role == ExportFileRole.raw) return;
    final facts = _localFileFactsFor(path);
    if (facts == null || facts.length <= 0) return;
    _localFactsPreciseAdopt(path, facts);
    if (expectedBytes != null && facts.length != expectedBytes) return;
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: facts.length,
    );
    if (fingerprint == null) return;
    // A transport captures its owner key at start; a same-raw-id MAC learn
    // can move that key to `mac:<M>` while the transfer is in flight. Resolve
    // the captured key through the live ownership map before recording so the
    // saved copy stays an owned local copy of that recorder.
    final deviceId = _ownershipIdForRawId(
      device != null ? device.id : _currentOwnershipId,
    );
    final existing = _exportProvenance.recordFor(path);
    if (existing != null &&
        existing.role == role &&
        _ownershipIdsMatch(existing.deviceId, deviceId) &&
        facts.length == existing.bytes &&
        (facts.mtimeUs == existing.modifiedUs ||
            (existing.sampleDigest.isNotEmpty &&
                fingerprint.sampleDigest == existing.sampleDigest))) {
      if (existing.deviceId == deviceId) return;
      // The stored record belongs to the same recorder but still carries an
      // earlier owner key (a same-raw-id MAC learn moved that key on). Keep
      // its identity, version and id-keyed transcript state; re-key only the
      // record to the canonical owner with the current file facts.
      try {
        _exportProvenance.recordVerified(
          path: path,
          role: role,
          origin: existing.origin,
          identity: existing.identity,
          sourceVersion: existing.sourceVersion,
          sourceBytes: existing.sourceBytes,
          deviceId: deviceId,
          bytes: fingerprint.length,
          modifiedUs: fingerprint.modifiedUs,
          changedUs: fingerprint.changedUs,
          sampleDigest: fingerprint.sampleDigest,
          liveToken: existing.liveToken,
        );
      } on ArgumentError {
        // A path without a file id cannot be recorded; leave it unrecorded.
      }
      return;
    }
    final id = ExportCatalog.fileIdFromPath(path);
    if (id != null) {
      final previousIdentity = existing?.identity ?? 0;
      String? first;
      String? preferred;
      for (final candidate in exportedPaths) {
        if (candidate == path) continue;
        if (ExportCatalog.fileIdFromPath(candidate) != id) continue;
        first ??= candidate;
        if (_exportIdentityOfPath(candidate) == previousIdentity) {
          preferred = candidate;
          break;
        }
      }
      final evacuationPath = preferred ?? first;
      if (_evacuateIdKeyedTranscriptState(id, evacuationPath)) {
        unawaited(_persistTranscripts());
      }
    }
    try {
      _exportProvenance.recordVerified(
        path: path,
        role: role,
        origin: origin,
        identity: _exportProvenance.allocateIdentity(),
        sourceVersion: 1,
        sourceBytes: fingerprint.length,
        deviceId: deviceId,
        bytes: fingerprint.length,
        modifiedUs: fingerprint.modifiedUs,
        changedUs: fingerprint.changedUs,
        sampleDigest: fingerprint.sampleDigest,
      );
    } on ArgumentError {
      // A path without a file id cannot be recorded; leave it unrecorded.
    }
  }

  /// Live record creation, adoption and checkpointing.
  void _syncLiveExportRecord(RealtimeStreamState s) {
    final path = s.path;
    if (path == null) return;
    final id = s.fileId;
    if (s.active) {
      if (id == null) return;
      if (id < 0) return;
      final epoch = _realtime.freshOpenEpochForFile(id);
      final existing = _exportProvenance.recordFor(path);
      if (_liveRecordEpochs[path] == epoch &&
          existing != null &&
          existing.origin == ExportOrigin.live &&
          existing.liveToken == s.takeToken &&
          existing.fileId == id) {
        // Same take already handled: a progress state stays O(1).
        return;
      }
      if (s.resumedSession) {
        if (existing != null) {
          // A resumed take continues whatever recording already lives at its
          // path (including a legacy adoption made by the scan after a
          // restart); it keeps identity, version and file stats.
          _exportProvenance.adoptResumedTake(
            path: path,
            liveToken: s.takeToken,
            deviceId: _currentOwnershipId,
          );
          _liveRecordEpochs[path] = epoch;
          return;
        }
      } else {
        // Fresh open: moved old paths no longer exist, so stale records of
        // this id are dropped before the new identity is minted. The fresh
        // open recreates the canonical path, so its old record must go too
        // even though a file exists there again.
        _exportProvenance.forgetMissingForFileId(id);
        _exportProvenance.forget(path);
      }
      final fingerprint = LocalFileFingerprint.capture(
        path,
        expectedLength: s.bytesReceived,
      );
      // The disk may lag the reported count: retry on a later active state.
      if (fingerprint == null) return;
      _exportProvenance.recordLiveOpen(
        path: path,
        fileId: id,
        deviceId: _currentOwnershipId,
        liveToken: s.takeToken,
        bytes: fingerprint.length,
        sourceVersion: 1,
        sourceBytes: fingerprint.length,
        modifiedUs: fingerprint.modifiedUs,
        changedUs: fingerprint.changedUs,
        sampleDigest: fingerprint.sampleDigest,
      );
      _liveRecordEpochs[path] = epoch;
      return;
    }
    if (s.bytesReceived <= 0) return;
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: s.bytesReceived,
    );
    if (fingerprint == null) return;
    final existing = _exportProvenance.recordFor(path);
    if (existing == null) {
      if (id == null || id < 0) return;
      _exportProvenance.recordLiveOpen(
        path: path,
        fileId: id,
        deviceId: _currentOwnershipId,
        liveToken: s.takeToken,
        bytes: fingerprint.length,
        sourceVersion: 1,
        sourceBytes: fingerprint.length,
        modifiedUs: fingerprint.modifiedUs,
        changedUs: fingerprint.changedUs,
        sampleDigest: fingerprint.sampleDigest,
      );
      _liveRecordEpochs[path] = _realtime.freshOpenEpochForFile(id);
      _localFactsPreciseAdopt(path, _factsFromFingerprint(path, fingerprint));
      return;
    }
    if (existing.origin != ExportOrigin.live || id == null) return;
    if (_liveRecordEpochs[path] != _realtime.freshOpenEpochForFile(id)) return;
    _exportProvenance.checkpointLive(
      path: path,
      bytes: fingerprint.length,
      sourceBytes: fingerprint.length,
      modifiedUs: fingerprint.modifiedUs,
      changedUs: fingerprint.changedUs,
      sampleDigest: fingerprint.sampleDigest,
    );
    _localFactsPreciseAdopt(path, _factsFromFingerprint(path, fingerprint));
  }

  /// Facts for one unrecorded catalogue path during legacy adoption.
  ///
  /// A supplied scan map is authoritative (a key it lists with a null fact
  /// means the scan found no usable file). Otherwise cached facts are used;
  /// paths with neither are skipped without any per-path fresh stat.
  _LocalFileFacts? _legacyAdoptionFactsFor(
    String path,
    Map<String, _LocalFileFacts?>? scannedFacts,
  ) {
    final key = _localFactsKey(path);
    if (scannedFacts != null && scannedFacts.containsKey(key)) {
      return scannedFacts[key];
    }
    return _localFileFacts[key];
  }

  /// Attributes unrecorded catalogue paths of the initial scan to the single
  /// known device. Yields every 32 paths so a large legacy library never
  /// blocks the UI isolate on the first upgraded launch.
  ///
  /// The known-device set is recomputed at entry and at every 32-path slice
  /// boundary, so a device change stops adoption at the next slice instead of
  /// attributing the rest of the batch to the wrong recorder.
  Future<void> _adoptLegacyCatalogPaths(
    Iterable<String> catalogPaths, {
    Map<String, _LocalFileFacts?>? scannedFacts,
    bool Function()? abort,
  }) async {
    bool stopped() => _disposed || (abort?.call() ?? false);
    var processed = 0;
    var sliceKnown = const <String>{};
    bool enterSlice() {
      if (stopped()) return false;
      final device = _currentOwnershipId;
      if (device == null) return false;
      if (!_exportIndexSettledForAdoption()) return false;
      final known = _knownExportDeviceIds();
      if (known.length != 1 || !known.contains(device)) return false;
      sliceKnown = known;
      return true;
    }

    if (!enterSlice()) return;
    for (final path in catalogPaths) {
      if (stopped()) return;
      if (ExportCatalog.isSupportedExportPath(path) &&
          _exportProvenance.recordFor(path) == null) {
        final facts = _legacyAdoptionFactsFor(path, scannedFacts);
        if (facts != null) {
          if (stopped()) return;
          _tryAdoptLegacyExport(path, facts, knownDeviceIds: sliceKnown);
        }
      }
      processed++;
      if (processed % 32 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (!enterSlice()) return;
      }
    }
  }

  /// Binds the Wi-Fi service to the device that owns the current link before
  /// every journal probe and transfer (clearing it when none is known).
  void _syncWifiDeviceId() {
    _wifi.deviceId = _currentOwnershipId;
  }

  /// A failed provenance load must not turn the background pass into
  /// a full re-download of the library on every launch. Logs one line.
  bool _autoTransferBlockedByProvenanceLoadFailure() {
    if (!_exportProvenance.loadFailed) return false;
    if (!_provenanceAutoTransferSuppressedLogged) {
      _provenanceAutoTransferSuppressedLogged = true;
      debugPrint(
        '[Exports] background auto transfer skipped: provenance index load '
        'failed',
      );
    }
    return true;
  }
}
