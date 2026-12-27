part of '../recorder_controller.dart';

/// Export provenance wiring shared by ownership, catalogue preference, the
/// verified-download record and the live-take records.
extension _RecorderControllerExportIdentity on RecorderController {
  /// Known recorder identities: the active / last-known device of this session
  /// plus every device id recorded in the provenance index. Inventory scans
  /// never contribute.
  Set<String> _knownExportDeviceIds() => <String>{
    if (activeDevice != null) activeDevice!.id,
    if (lastKnownDevice != null) lastKnownDevice!.id,
    ..._exportProvenance.knownDeviceIds,
  };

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
  /// Returns whether the file is now owned by the current device.
  bool _tryAdoptLegacyExport(String path, _LocalFileFacts facts) {
    final deviceId = _currentDeviceId;
    if (deviceId == null) return false;
    if (!_exportIndexSettledForAdoption()) return false;
    final known = _knownExportDeviceIds();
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
  ) {
    if (facts.length == record.bytes && facts.mtimeUs == record.modifiedUs) {
      return true;
    }
    if (_isActiveLiveRecordForPath(record, path)) {
      final active = realtimeState;
      final uncheckpointed = record.modifiedUs == 0 && record.changedUs == 0;
      if (uncheckpointed && facts.length <= active.bytesReceived) return true;
      if (facts.length > record.bytes &&
          facts.length <= active.bytesReceived) {
        return true;
      }
    }
    // An uncheckpointed record has no digest to match outside the live branch.
    if (record.sampleDigest.isEmpty) return false;
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: record.bytes,
    );
    return fingerprint != null &&
        fingerprint.sampleDigest == record.sampleDigest;
  }

  /// Ownership: whether [path] is evidence of a local copy of the current
  /// device's file.
  bool _exportOwnedByCurrentDevice(String path, _LocalFileFacts facts) {
    final currentDevice = _currentDeviceId;
    // Without a current device there is nothing to bind the copy to.
    if (currentDevice == null) return true;
    final record = _exportProvenance.recordFor(path);
    if (record != null) {
      // A record without a device is evidence for no device at all.
      if (record.deviceId == null) return false;
      // Another device's copy is never this device's copy.
      if (record.deviceId != currentDevice) return false;
      return _provenanceRecordMatchesDisk(record, path, facts);
    }
    // An unrecorded file is only attributed when the index and the persisted
    // device are settled: fail closed.
    if (!_exportIndexSettledForAdoption()) return false;
    return _tryAdoptLegacyExport(path, facts);
  }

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
      final facts = _localFileFacts.remove(oldPath);
      if (facts != null) _localFileFacts[preserved] = facts;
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
    final facts = _localFileFactsFor(path, fresh: true);
    if (facts == null || facts.length <= 0) return;
    if (expectedBytes != null && facts.length != expectedBytes) return;
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: facts.length,
    );
    if (fingerprint == null) return;
    final deviceId = device != null ? device.id : _currentDeviceId;
    final existing = _exportProvenance.recordFor(path);
    if (existing != null &&
        existing.role == role &&
        existing.deviceId == deviceId &&
        facts.length == existing.bytes &&
        (facts.mtimeUs == existing.modifiedUs ||
            (existing.sampleDigest.isNotEmpty &&
                fingerprint.sampleDigest == existing.sampleDigest))) {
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
            deviceId: _currentDeviceId,
          );
          _liveRecordEpochs[path] = epoch;
          return;
        }
      } else {
        // Fresh open: moved old paths no longer exist, so stale records of
        // this id are dropped before the new identity is minted.
        _exportProvenance.forgetMissingForFileId(id);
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
        deviceId: _currentDeviceId,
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
        deviceId: _currentDeviceId,
        liveToken: s.takeToken,
        bytes: fingerprint.length,
        sourceVersion: 1,
        sourceBytes: fingerprint.length,
        modifiedUs: fingerprint.modifiedUs,
        changedUs: fingerprint.changedUs,
        sampleDigest: fingerprint.sampleDigest,
      );
      _liveRecordEpochs[path] = _realtime.freshOpenEpochForFile(id);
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
  }

  /// Attributes unrecorded catalogue paths of the initial scan to the single
  /// known device. Yields every 32 paths so a large legacy library never
  /// blocks the UI isolate on the first upgraded launch.
  Future<void> _adoptLegacyCatalogPaths(Iterable<String> catalogPaths) async {
    final currentDevice = _currentDeviceId;
    if (currentDevice == null) return;
    if (!_exportIndexSettledForAdoption()) return;
    final known = _knownExportDeviceIds();
    if (known.length != 1 || !known.contains(currentDevice)) return;
    var processed = 0;
    for (final path in catalogPaths) {
      processed++;
      if (ExportCatalog.isSupportedExportPath(path) &&
          _exportProvenance.recordFor(path) == null) {
        final facts = _localFileFactsFor(path, fresh: true);
        if (facts != null) _tryAdoptLegacyExport(path, facts);
      }
      if (processed % 32 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (_disposed) return;
      }
    }
  }

  /// Binds the Wi-Fi service to the device that owns the current link before
  /// every journal probe and transfer (clearing it when none is known).
  void _syncWifiDeviceId() {
    _wifi.deviceId = _currentDeviceId;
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
