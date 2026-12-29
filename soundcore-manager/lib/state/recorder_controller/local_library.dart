part of '../recorder_controller.dart';

/// App-written artifact suffixes, longest first, matching the stem rules of
/// [LocalExportDerivatives] (which keeps its own private copy).
const List<String> _ownedArtifactSuffixes = <String>[
  '.opus.incomplete',
  '.wav.part',
  '.opus.part',
  '.opus.bin.ogg',
  '.ogg',
  '.wav',
  '.opus.bin',
  '.opus',
];
final RegExp _ownedOggTempSuffix = RegExp(r'\.ogg\.tmp(?:\.\d+)?$');
final RegExp _ownedOpusPartTempSuffix = RegExp(r'\.opus\.part\.\d+$');
final RegExp _ownedWavPartTempSuffix = RegExp(r'\.wav\.part\.\d+$');

/// Refusal of the explicit-delete directory mode check: the directory can be
/// listed, but it has no write or search permission.
///
/// Stays a [FileSystemException] for callers that only inspect
/// [message]/[path]; the type lets the delete precheck report a mode-check
/// refusal separately from a directory listing failure.
class _ExportDirectoryNotWritableException extends FileSystemException {
  const _ExportDirectoryNotWritableException(super.message, super.path);
}

/// One parent directory's listing, indexed for an explicit-delete batch.
///
/// Built once per directory from [_listExportDirectoryForDelete]'s entries so
/// every selected path in that directory resolves its same-recording
/// candidates from memory instead of listing the directory again. Recorded
/// stem identities and identity groupings are computed lazily and cached per
/// [dirPath], so a batch with many selected paths sharing a directory pays each
/// provenance lookup at most once.
class _ExportDirDeleteIndex {
  _ExportDirDeleteIndex({
    required this.dirPath,
    required this.byFileId,
    required this.byIdStem,
    required int Function(String stem) stemIdentity,
  }) : _stemIdentityLookup = stemIdentity;

  final String dirPath;

  /// Supported first-level files of each file id, in listing order.
  final Map<int, List<String>> byFileId;

  /// Owned first-level files grouped by parsed file id and stem, in listing
  /// order.
  final Map<int, Map<String, List<String>>> byIdStem;

  final int Function(String stem) _stemIdentityLookup;
  final Map<String, int> _stemIdentities = <String, int>{};
  final Map<int, Set<String>> _sameIdSupported = <int, Set<String>>{};
  final Map<int, Map<int, Set<String>>> _stemsByIdentity =
      <int, Map<int, Set<String>>>{};

  /// Listed supported files of [id] as a set, computed once per id.
  Set<String> sameIdSupportedFor(int id) => _sameIdSupported.putIfAbsent(
    id,
    () => <String>{...?byFileId[id]},
  );

  /// Recorded identity that owns [stem] in [dirPath], computed once.
  int stemIdentityOf(String stem) =>
      _stemIdentities.putIfAbsent(stem, () => _stemIdentityLookup(stem));

  /// Owned stems of [id] grouped by their recorded identity, computed once per
  /// id.
  Map<int, Set<String>> stemsByIdentityFor(int id) =>
      _stemsByIdentity.putIfAbsent(id, () {
        final byIdentity = <int, Set<String>>{};
        final stems = byIdStem[id];
        if (stems != null) {
          for (final stem in stems.keys) {
            byIdentity
                .putIfAbsent(stemIdentityOf(stem), () => <String>{})
                .add(stem);
          }
        }
        return byIdentity;
      });
}

/// Memoised `(key, dir, base, id)` view of one raw export path.
///
/// [key] is the normalized absolute path used by every facts/snapshot map,
/// [dir] the normalized parent directory, [base] the file name, and [id] the
/// leading numeric file id parsed lazily on first use.
class _LocalFactsPathLookup {
  _LocalFactsPathLookup({
    required this.key,
    required this.dir,
    required this.base,
  });

  final String key;
  final String dir;
  final String base;
  int? _parsedId;
  bool _idResolved = false;

  /// Leading numeric file id of [base], parsed once on first use.
  int? get id {
    if (!_idResolved) {
      _parsedId = ExportCatalog.fileIdFromPath(key);
      _idResolved = true;
    }
    return _parsedId;
  }
}

extension _RecorderControllerLocalLibrary on RecorderController {
  Future<void> _loadPersistedTranscripts() async {
    _transcriptsLoadPending = true;
    try {
      final result = await TranscriptStore.loadResult();
      _transcriptsLoadFailed = !result.ok;
      if (!result.ok) {
        notifyListeners();
        return;
      }
      final saved = result.data;
      String renamePath(String path) => _transcriptRenames[path] ?? path;
      // Merge so a transcript completed during startup is never overwritten,
      // while local deletions/renames from the load window stay authoritative.
      for (final entry in saved.byPath.entries) {
        final src = entry.key;
        if (_transcriptDeletedPaths.contains(src)) continue;
        final dest = renamePath(src);
        if (_transcriptDeletedPaths.contains(dest)) continue;
        if (dest != src) {
          if (transcriptsByPath.containsKey(dest)) continue;
          transcriptsByPath[dest] = entry.value;
        } else {
          transcriptsByPath.putIfAbsent(src, () => entry.value);
        }
      }
      for (final entry in saved.byFileId.entries) {
        if (_transcriptDeletedFileIds.contains(entry.key)) continue;
        transcriptsByFileId.putIfAbsent(entry.key, () => entry.value);
      }
      for (final entry in saved.segmentsByPath.entries) {
        final src = entry.key;
        if (_transcriptDeletedPaths.contains(src)) continue;
        final dest = renamePath(src);
        if (_transcriptDeletedPaths.contains(dest)) continue;
        if (dest != src) {
          if (transcriptSegmentsByPath.containsKey(dest)) continue;
          transcriptSegmentsByPath[dest] = entry.value;
        } else {
          transcriptSegmentsByPath.putIfAbsent(src, () => entry.value);
        }
      }
      for (final entry in saved.segmentsByFileId.entries) {
        if (_transcriptDeletedFileIds.contains(entry.key)) continue;
        transcriptSegmentsByFileId.putIfAbsent(entry.key, () => entry.value);
      }
      void mergeAliasPath(String src, Map<String, String> aliasMap) {
        if (_transcriptDeletedPaths.contains(src)) return;
        final dest = renamePath(src);
        if (_transcriptDeletedPaths.contains(dest)) return;
        final blocked = <String>{
          ...?_transcriptDeletedAliasSpeakersByPath[src],
          ...?_transcriptDeletedAliasSpeakersByPath[dest],
        };
        final filtered = <String, String>{
          for (final entry in aliasMap.entries)
            if (!blocked.contains(entry.key) &&
                entry.value.trim().isNotEmpty)
              entry.key: entry.value,
        };
        if (filtered.isEmpty) return;
        final existing = speakerAliasesByPath[dest];
        if (existing == null) {
          speakerAliasesByPath[dest] = filtered;
        } else {
          for (final entry in filtered.entries) {
            existing.putIfAbsent(entry.key, () => entry.value);
          }
        }
      }

      for (final entry in saved.aliasesByPath.entries) {
        mergeAliasPath(entry.key, entry.value);
      }
      for (final entry in saved.aliasesByFileId.entries) {
        final id = entry.key;
        if (_transcriptDeletedFileIds.contains(id)) continue;
        final blocked =
            _transcriptDeletedAliasSpeakersByFileId[id] ?? const <String>{};
        final filtered = <String, String>{
          for (final item in entry.value.entries)
            if (!blocked.contains(item.key) &&
                item.value.trim().isNotEmpty)
              item.key: item.value,
        };
        if (filtered.isEmpty) continue;
        final existing = speakerAliasesByFileId[id];
        if (existing == null) {
          speakerAliasesByFileId[id] = filtered;
        } else {
          for (final item in filtered.entries) {
            existing.putIfAbsent(item.key, () => item.value);
          }
        }
      }
      String mapMetadataKey(String key) {
        if (!key.startsWith('path:')) return key;
        final old = key.substring(5);
        final renamed = _transcriptRenames[old];
        return renamed == null ? key : 'path:$renamed';
      }

      bool deletedMetadata(String key) =>
          _transcriptDeletedMetadataKeys.contains(key) ||
          (key.startsWith('path:') &&
              _transcriptDeletedPaths.contains(key.substring(5)));
      for (final entry in saved.metadata.entries) {
        final src = entry.key;
        if (deletedMetadata(src)) continue;
        final dest = mapMetadataKey(src);
        if (deletedMetadata(dest)) continue;
        _transcriptMetadata.putIfAbsent(dest, () => entry.value);
      }
      bool deletedTranslation(String key) =>
          _transcriptDeletedTranslationKeys.contains(key) ||
          (key.startsWith('path:') &&
              _transcriptDeletedPaths.contains(key.substring(5)));
      for (final entry in saved.translations.entries) {
        final src = entry.key;
        if (deletedTranslation(src)) continue;
        final dest = mapMetadataKey(src);
        if (deletedTranslation(dest)) continue;
        final metadata = _transcriptMetadata[dest];
        if (metadata?.revision == entry.value.sourceRevision) {
          _recordingTranslations.putIfAbsent(dest, () => entry.value);
        }
      }
      notifyListeners();
    } finally {
      _transcriptsLoadPending = false;
      _clearTranscriptLoadTombstones();
    }
  }

  Future<void> _persistTranscripts({bool strict = false}) async {
    await _transcriptsLoaded;
    // The startup load merges the stored table into memory. When it could not
    // read/adopt the file, the in-memory table never saw the stored bytes, and
    // `TranscriptStore.save` replaces the file wholesale (`.tmp` + rename) — it
    // never merges. Writing here would destroy a library this process never
    // read, so fail closed for every caller: skip the write, keep the in-memory
    // table usable for the current run, and let a strict caller observe the
    // refusal. The stored file stays byte-identical.
    if (_transcriptsLoadFailed) {
      const reason = '转写库读取失败，已停止写盘';
      logAppError(reason, StateError('transcripts.json unreadable'));
      if (strict) {
        throw StateError(AppL10n.current.localLibraryTranscriptStoreUnreadable);
      }
      return;
    }
    await TranscriptStore.save(
      byPath: transcriptsByPath,
      byFileId: transcriptsByFileId,
      aliasesByPath: speakerAliasesByPath,
      aliasesByFileId: speakerAliasesByFileId,
      metadata: _transcriptMetadata,
      translations: _recordingTranslations,
      segmentsByPath: transcriptSegmentsByPath,
      segmentsByFileId: transcriptSegmentsByFileId,
      strict: strict,
    );
  }

  Map<String, String> _speakerAliasesForPath(String path) {
    final direct = speakerAliasesByPath[path];
    if (direct != null) return direct;
    final id = fileIdFromPath(path);
    return id == null ? const {} : speakerAliasesByFileId[id] ?? const {};
  }

  void _setSpeakerAlias<K>(
    Map<K, Map<String, String>> aliasesByRecording,
    K recording,
    String speakerId,
    String alias,
    String defaultLabel,
  ) {
    if (alias == defaultLabel) {
      final aliases = aliasesByRecording[recording];
      aliases?.remove(speakerId);
      if (aliases?.isEmpty ?? false) aliasesByRecording.remove(recording);
      return;
    }
    aliasesByRecording.putIfAbsent(
      recording,
      () => <String, String>{},
    )[speakerId] = alias;
  }

  void _beginLocalFactsRead() {
    _localFactsReadGeneration++;
    _localFactsRecheckedCandidates.clear();
    _localFactsReadVerdicts.clear();
    _localFactsReadStagedEntries.clear();
    _localFactsReadVerifyUsed = 0;
    _localFactsReadUnknown = false;
  }

  /// Applies the directory-entry updates staged by verifications in this read
  /// entry in place: one map entry per update, no map copy.
  void _finishLocalFactsRead() {
    if (_localFactsReadStagedEntries.isEmpty) return;
    for (final change in _localFactsReadStagedEntries.entries) {
      final snapshot = _localDirSnapshots[change.key];
      if (snapshot == null) continue;
      for (final entry in change.value.entries) {
        final value = entry.value;
        if (value == null) {
          snapshot.entries.remove(entry.key);
        } else {
          snapshot.entries[entry.key] = value;
        }
      }
    }
    _localFactsReadStagedEntries.clear();
  }

  void _invalidateAllLocalFacts() {
    _localDirSnapshots.clear();
    _localFileFacts.clear();
    _localOwnershipProofs.clear();
    _localFactsRecheckedCandidates.clear();
    _localFactsReadVerdicts.clear();
    _localFactsReadStatusByKey.clear();
    _localFactsReadStagedEntries.clear();
    _localFactsPathIndex.clear();
    _localFactsReconcileEpoch++;
    _localFactsReconcileRunId++;
    _localFactsReconcileScheduled = false;
    _localFactsReconcileRunning = false;
    _localFactsReconcileQueued = false;
    final done = _localFactsReconcileDone;
    _localFactsReconcileDone = null;
    if (done != null && !done.isCompleted) done.complete();
    final queuedDone = _localFactsReconcileQueuedDone;
    _localFactsReconcileQueuedDone = null;
    if (queuedDone != null && !queuedDone.isCompleted) queuedDone.complete();
  }

  int _syncStorageSize(String path) {
    _localStorageStatCount++;
    try {
      final stat = File(path).statSync();
      if (stat.type == FileSystemEntityType.file) return stat.size;
    } catch (error) {
      debugPrint('local storage size failed for $path: $error');
    }
    return 0;
  }

  void _tombstoneTranscriptFileId(int fileId) {
    if (!_transcriptsLoadPending) return;
    _transcriptDeletedFileIds.add(fileId);
    _transcriptDeletedMetadataKeys.add('file:$fileId');
    _transcriptDeletedTranslationKeys.add('file:$fileId');
  }

  void _tombstoneTranscriptPath(String path) {
    if (!_transcriptsLoadPending) return;
    _transcriptDeletedPaths.add(path);
    _transcriptDeletedMetadataKeys.add('path:$path');
    _transcriptDeletedTranslationKeys.add('path:$path');
    final key = _recordingKey(path: path);
    _transcriptDeletedMetadataKeys.add(key);
    _transcriptDeletedTranslationKeys.add(key);
    final id = fileIdFromPath(path);
    if (id != null) _tombstoneTranscriptFileId(id);
  }

  void _recordTranscriptRename(String oldPath, String newPath) {
    if (!_transcriptsLoadPending || oldPath == newPath) return;
    // Compose a chain (old → mid → new) so the merge follows every hop.
    final updated = <String, String>{};
    for (final entry in _transcriptRenames.entries) {
      updated[entry.key] = entry.value == oldPath ? newPath : entry.value;
    }
    updated[oldPath] = newPath;
    _transcriptRenames
      ..clear()
      ..addAll(updated);
    final oldBlocked = _transcriptDeletedAliasSpeakersByPath.remove(oldPath);
    if (oldBlocked != null && oldBlocked.isNotEmpty) {
      _transcriptDeletedAliasSpeakersByPath
          .putIfAbsent(newPath, () => <String>{})
          .addAll(oldBlocked);
    }
  }

  void _clearTranscriptLoadTombstones() {
    _transcriptDeletedPaths.clear();
    _transcriptDeletedFileIds.clear();
    _transcriptDeletedMetadataKeys.clear();
    _transcriptDeletedTranslationKeys.clear();
    _transcriptRenames.clear();
    _transcriptDeletedAliasSpeakersByPath.clear();
    _transcriptDeletedAliasSpeakersByFileId.clear();
  }

  /// Removes the previous take's local catalogue row and sidecars for [fileId].
  ///
  /// The stream has already quarantined the old audio (or is about to, for a
  /// supersede finalize). The canonical `<id>.wav`/`<id>.opus` must stop being
  /// presented as the new take's local copy: keeping a stale row would also
  /// win [ExportCatalog.newestPathsFirst] over the new `.opus` and make the
  /// session point at a file that no longer exists. Transcripts, speaker
  /// aliases, durations and translations for that id belong to the old bytes
  /// and are dropped with it; the audio itself stays in `exports/.quarantine`.
  ///
  /// Only called on a *proven* reuse (see [_streamFreshReuseIsProven]). The
  /// catalogue-row projection cleanup that must run unconditionally lives in
  /// [_invalidateReusedFilePresentation].
  Future<void> _retireLocalSidecarsForReusedFile(
    int fileId, {
    TakeIdentity? oldTake,
  }) async {
    // The synchronous in-memory cleanup must finish before the first await:
    // a new take's final can arrive while the marker/transcript disk writes
    // below are pending, and clearing these maps afterwards would erase the
    // new take's freshly stored transcript and token.
    // The id now names new bytes: a cleanup marker for the old Opus must never
    // suppress the new take's WAV conversion.
    _wavCleanupLabels.remove(fileId);
    // The transcript token describes the old take's bytes. It must be retired
    // with the id even when the strict path check below fails closed: keeping
    // it could let an old final's token masquerade as the new take's text in
    // [recordingView].
    _asrFinalTokenByFileId.remove(fileId);
    final exactPath = oldTake?.exactPath;
    if (exactPath == null) {
      // Without the old take's exact path there is no proof which bytes a
      // transcript/alias/duration belongs to. Fail closed: keep every sidecar
      // (the old audio itself is already preserved in quarantine).
      stderr.writeln(
        '[MicMode] keep sidecars for reused $fileId: no exact old path',
      );
      await (await _wavMarkerStore()).remove(fileId);
      return;
    }
    final oldPaths = <String>{
      exactPath,
      p.join(p.dirname(exactPath), '$fileId.opus'),
      p.join(p.dirname(exactPath), '$fileId.wav'),
      p.join(p.dirname(exactPath), '$fileId.ogg'),
      p.join(p.dirname(exactPath), '$fileId.opus.bin'),
    };
    // The old audio/sidecars were moved to quarantine or deleted by the fresh
    // open; records of paths that no longer exist must not outlive them.
    final goneDirs = <String>{};
    for (final path in oldPaths) {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        _exportProvenance.forget(path);
        _localFactsPreciseRemove(path);
        goneDirs.add(p.dirname(_localFactsKey(path)));
      }
    }
    if (goneDirs.isNotEmpty) _localFactsPreciseRefreshDirs(goneDirs);
    bool isOldSidecar(String path) =>
        oldPaths.contains(path) && p.basename(path) != '$fileId.opus';
    if (_transcriptsLoadPending) {
      _tombstoneTranscriptFileId(fileId);
      for (final path in oldPaths) {
        _tombstoneTranscriptPath(path);
      }
      _transcriptDeletedMetadataKeys.add('file:$fileId');
      _transcriptDeletedTranslationKeys.add('file:$fileId');
    }
    final removedPaths = <String>[
      for (final path in exportedPaths.toList())
        if (ExportCatalog.fileIdFromPath(path) == fileId && isOldSidecar(path))
          path,
    ];
    transcriptsByPath.removeWhere((path, _) => isOldSidecar(path));
    // The canonical `<id>.opus` row is the new take's own audio path, but a
    // transcript already stored under it was written for the old bytes (finals
    // are dual-keyed by path + fileId). Drop it with the id; otherwise
    // [recordingView] would show the old take's text for the new take whenever
    // the fileId is reused.
    transcriptsByPath.remove(p.join(p.dirname(exactPath), '$fileId.opus'));
    transcriptSegmentsByPath.removeWhere((path, _) => isOldSidecar(path));
    transcriptSegmentsByPath.remove(
      p.join(p.dirname(exactPath), '$fileId.opus'),
    );
    speakerAliasesByPath.removeWhere((path, _) => isOldSidecar(path));
    _localDurations.removeWhere((path, _) => isOldSidecar(path));
    transcriptsByFileId.remove(fileId);
    transcriptSegmentsByFileId.remove(fileId);
    speakerAliasesByFileId.remove(fileId);
    final key = 'file:$fileId';
    _transcriptMetadata.remove(key);
    _recordingTranslations.remove(key);
    if (removedPaths.isNotEmpty) {
      final drop = removedPaths.toSet();
      _replaceExportedPaths(
        exportedPaths.where((path) => !drop.contains(path)),
      );
    }
    // A WAV conversion still running for the old bytes no longer needs a book
    // entry here: it captured the file id's fresh-open epoch and quarantines
    // its own output when that epoch changed. A stale `<id>.wav` that already
    // landed is handled by the stream's fresh scan and by
    // [_invalidateReusedFilePresentation] (row) / the next conversion
    // (artifact).
    await (await _wavMarkerStore()).remove(fileId);
    await _persistTranscripts();
  }

  /// Moves a superseded derived file out of the export directory.
  ///
  /// Quarantine (never delete) keeps the old bytes recoverable; the catalogue
  /// row is dropped either way so the reused id can point at the new take. The
  /// row is dropped *before* the existence check: a file that already vanished
  /// must not keep a phantom row that claims the new take has a local copy.
  Future<void> _quarantineStaleExport(String path) async {
    // Forgotten before the existence check: a path that already vanished must
    // not keep a provenance record claiming it is still a local copy.
    _exportProvenance.forget(path);
    _wavArtifactEpochs.remove(path);
    _replaceExportedPaths(exportedPaths.where((listed) => listed != path));
    try {
      final file = File(path);
      if (!await file.exists()) return;
      final dir = await _localExportDirectory();
      final quarantine = Directory(p.join(dir.path, '.quarantine'));
      await quarantine.create(recursive: true);
      final base = p.basename(path);
      var micros = DateTime.now().microsecondsSinceEpoch;
      var target = p.join(
        quarantine.path,
        quarantinedExportFileName(base, null, micros),
      );
      // Quarantined bytes are never overwritten: a second artifact quarantined
      // in the same microsecond takes the next free name.
      while (FileSystemEntity.typeSync(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        micros++;
        target = p.join(
          quarantine.path,
          quarantinedExportFileName(base, null, micros),
        );
      }
      await file.rename(target);
      _localFactsPreciseRemove(path);
      _localFactsPreciseRefreshDirs(<String>{p.dirname(_localFactsKey(path))});
    } catch (error) {
      debugPrint('[Exports] stale export quarantine failed: $error');
    }
  }

  /// Resolves the memoised lookup for a raw path.
  ///
  /// [key] is the normalized absolute path used by every facts/snapshot map,
  /// [dir] the normalized parent directory and [base] the file name.
  _LocalFactsPathLookup _localFactsPathOf(String path) {
    final cached = _localFactsPathIndex[path];
    if (cached != null) return cached;
    final key = p.normalize(p.absolute(path));
    final value = _LocalFactsPathLookup(
      key: key,
      dir: p.dirname(key),
      base: p.basename(key),
    );
    if (_localFactsPathIndex.length >= 8192) _localFactsPathIndex.clear();
    _localFactsPathIndex[path] = value;
    return value;
  }

  String _localFactsKey(String path) => _localFactsPathOf(path).key;

  /// Fresh synchronous disk facts for one local export path.
  ///
  /// Only facts are cached — never a completeness verdict. Every answer is
  /// recomputed from these facts plus the *current* device manifest, so a list
  /// refresh cannot be hidden by a stale boolean.
  ///
  /// This is the action-entry read (delete confirmation, transfer target,
  /// ownership checks); the display path never calls it and answers from the
  /// index through [_readLocalCopy] instead. A missing, non-regular or empty
  /// file clears the cached facts and the snapshot entry and returns null; an
  /// unexpected error returns null and leaves both untouched.
  ///
  /// [mtimeMs] is part of the cache key: an append, a truncation, a rewrite or
  /// a `.part` rename changes it. [wavDurationMs] is the one fact whose content
  /// is not fully described by length+mtime, so the background reconciliation
  /// re-reads it once it is older than [_localWavHeaderTtl]; this read and the
  /// delete-confirmation paths ([hasLocalExportCopyFresh]) always read it.
  _LocalFileFacts? _localFileFactsFor(String path) {
    _localFileFactsProbeCount++;
    final lookup = _localFactsPathOf(path);
    final key = lookup.key;
    final dir = lookup.dir;
    final base = lookup.base;
    _localFileStatCount++;
    try {
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
        _localFileFacts.remove(key);
        _removeLocalDirEntryNow(dir, base);
        return null;
      }
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
        _localFileFacts.remove(key);
        _removeLocalDirEntryNow(dir, base);
        return null;
      }
      final facts = _buildLocalFileFacts(
        path,
        stat.size,
        stat.modified.microsecondsSinceEpoch,
      );
      _localFileFacts[key] = facts;
      return facts;
    } catch (_) {
      // A defensive failure leaves cached facts and the entry untouched.
      return null;
    }
  }

  /// Builds facts from already-stat'ed [length]/[mtimeUs].
  _LocalFileFacts _buildLocalFileFacts(String path, int length, int mtimeUs) {
    final name = p.basename(path);
    return _LocalFileFacts(
      length: length,
      mtimeUs: mtimeUs,
      mtimeMs: mtimeUs ~/ 1000,
      wavDurationMs: name.endsWith('.wav')
          ? _readWavDurationMsSync(path, length)
          : null,
      wavHeaderReadAt: _now(),
    );
  }

  /// Resolves the directory snapshot for one read entry.
  ///
  /// An absent snapshot costs one directory stat and installs a stamp-only
  /// snapshot (no listing, no child stats). An existing snapshot is re-stamped
  /// at most once per read entry: an equal stamp reuses its entries, a
  /// different stamp (or a previous missing/error status) triggers the one
  /// synchronous re-list that keeps external directory changes visible in the
  /// same frame.
  _LocalDirSnapshot _localDirSnapshotForRead(String normalizedDir) {
    final generation = _localFactsReadGeneration;
    final existing = _localDirSnapshots[normalizedDir];
    if (existing == null) {
      var modifiedUs = -1;
      var changedUs = -1;
      var status = _LocalDirStatus.missing;
      try {
        _localDirStatCount++;
        final stat = Directory(normalizedDir).statSync();
        if (stat.type == FileSystemEntityType.directory) {
          status = _LocalDirStatus.listed;
          modifiedUs = stat.modified.microsecondsSinceEpoch;
          changedUs = stat.changed.microsecondsSinceEpoch;
        }
      } catch (_) {
        status = _LocalDirStatus.error;
      }
      final snapshot = status == _LocalDirStatus.listed
          ? _LocalDirSnapshot(
              status: status,
              modifiedUs: modifiedUs,
              changedUs: changedUs,
              entries: <String, _LocalDirEntry>{},
              lastDirStatGeneration: generation,
              entriesFull: false,
            )
          : _LocalDirSnapshot(
              status: status,
              modifiedUs: -1,
              changedUs: -1,
              entries: <String, _LocalDirEntry>{},
              lastDirStatGeneration: generation,
              entriesFull: status == _LocalDirStatus.missing,
            );
      _localDirSnapshots[normalizedDir] = snapshot;
      return snapshot;
    }
    if (existing.lastDirStatGeneration == generation) return existing;
    var modifiedUs = -1;
    var changedUs = -1;
    var isDirectory = false;
    var statFailed = false;
    try {
      _localDirStatCount++;
      final stat = Directory(normalizedDir).statSync();
      if (stat.type == FileSystemEntityType.directory) {
        isDirectory = true;
        modifiedUs = stat.modified.microsecondsSinceEpoch;
        changedUs = stat.changed.microsecondsSinceEpoch;
      }
    } catch (_) {
      statFailed = true;
    }
    if (!isDirectory) {
      final replacement = statFailed
          ? existing.copyWith(
              status: _LocalDirStatus.error,
              modifiedUs: -1,
              changedUs: -1,
              lastDirStatGeneration: generation,
              entriesFull: false,
            )
          : _LocalDirSnapshot(
              status: _LocalDirStatus.missing,
              modifiedUs: -1,
              changedUs: -1,
              entries: <String, _LocalDirEntry>{},
              lastDirStatGeneration: generation,
              entriesFull: true,
            );
      _localDirSnapshots[normalizedDir] = replacement;
      return replacement;
    }
    if (existing.status == _LocalDirStatus.listed &&
        existing.modifiedUs == modifiedUs &&
        existing.changedUs == changedUs) {
      final reused = _LocalDirSnapshot(
        status: _LocalDirStatus.listed,
        modifiedUs: modifiedUs,
        changedUs: changedUs,
        entries: existing.entries,
        lastDirStatGeneration: generation,
        entriesFull: existing.entriesFull,
      );
      _localDirSnapshots[normalizedDir] = reused;
      return reused;
    }
    // Stamp changed, or the previous status was missing/error: one synchronous
    // re-list of the directory's regular files keeps external changes visible
    // in the same frame.
    final entries = <String, _LocalDirEntry>{};
    try {
      _exportDirectoryListCount++;
      for (final child in Directory(
        normalizedDir,
      ).listSync(followLinks: false)) {
        if (child is! File) continue;
        final base = p.basename(child.path);
        try {
          _localFileStatCount++;
          final stat = child.statSync();
          if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
            continue;
          }
          entries[base] = _LocalDirEntry(
            isFile: true,
            length: stat.size,
            mtimeUs: stat.modified.microsecondsSinceEpoch,
          );
        } catch (_) {
          // A vanished or unreadable child is not a valid local copy.
        }
      }
      final listed = _LocalDirSnapshot(
        status: _LocalDirStatus.listed,
        modifiedUs: modifiedUs,
        changedUs: changedUs,
        entries: entries,
        lastDirStatGeneration: generation,
        entriesFull: true,
      );
      _localDirSnapshots[normalizedDir] = listed;
      return listed;
    } on PathNotFoundException {
      final missing = _LocalDirSnapshot(
        status: _LocalDirStatus.missing,
        modifiedUs: -1,
        changedUs: -1,
        entries: <String, _LocalDirEntry>{},
        lastDirStatGeneration: generation,
        entriesFull: true,
      );
      _localDirSnapshots[normalizedDir] = missing;
      return missing;
    } catch (_) {
      final error = existing.copyWith(
        status: _LocalDirStatus.error,
        modifiedUs: -1,
        changedUs: -1,
        lastDirStatGeneration: generation,
        entriesFull: false,
      );
      _localDirSnapshots[normalizedDir] = error;
      return error;
    }
  }

  /// Stages one directory-entry update made by verification in this read
  /// entry; [_finishLocalFactsRead] applies it in place when the read entry ends.
  void _stageLocalDirEntry(
    String normalizedDir,
    String base,
    _LocalDirEntry? entry,
  ) {
    final staged = _localFactsReadStagedEntries[normalizedDir];
    if (staged == null) {
      _localFactsReadStagedEntries[normalizedDir] = <String, _LocalDirEntry?>{
        base: entry,
      };
    } else {
      staged[base] = entry;
    }
  }

  /// Immediately removes [base] from [normalizedDir]'s snapshot entry map.
  ///
  /// Used by fresh reads (which run outside a read entry); a missing snapshot
  /// or an absent entry is a no-op.
  void _removeLocalDirEntryNow(String normalizedDir, String base) {
    final snapshot = _localDirSnapshots[normalizedDir];
    if (snapshot == null) return;
    snapshot.entries.remove(base);
  }

  bool _factsMatchLocalFile(
    _LocalFileFacts facts,
    OfflineFileEntry file,
    String base,
  ) => _matchesExactLocalCopy(
    name: base,
    length: facts.length,
    wavDurationMs: facts.wavDurationMs,
    file: file,
  );

  /// One candidate evaluation of the bounded synchronous read path.
  ///
  /// Returns [LocalCopyStatus.exact] only from a memory-positive answer or a
  /// verification whose facts match and are owned by the current device.
  /// Memoises the verdict per candidate key for this read entry and records
  /// the last status shown for the key.
  LocalCopyStatus _readLocalCopy(OfflineFileEntry file, String path) {
    _localFileFactsProbeCount++;
    final lookup = _localFactsPathOf(path);
    final key = lookup.key;
    final dir = lookup.dir;
    final base = lookup.base;
    final memo = _localFactsReadVerdicts[key];
    if (memo != null) return memo;

    final snapshot = _localDirSnapshotForRead(dir);
    LocalCopyStatus status;
    if (snapshot.status == _LocalDirStatus.missing) {
      _localFileFacts.remove(key);
      status = LocalCopyStatus.missing;
    } else if (snapshot.status == _LocalDirStatus.error) {
      status = LocalCopyStatus.unknown;
    } else {
      final entry = snapshot.entries[base];
      if (entry != null && (!entry.isFile || entry.length <= 0)) {
        _localFileFacts.remove(key);
        status = LocalCopyStatus.missing;
      } else if (entry == null && snapshot.entriesFull) {
        _localFileFacts.remove(key);
        status = LocalCopyStatus.missing;
      } else if (entry == null) {
        // Stamp-only snapshot: absence is not evidence of absence.
        status = _keepsUnknownVerdict(key)
            ? LocalCopyStatus.unknown
            : _verifyLocalCopyCandidate(file, path, key, dir, base, null);
      } else {
        status = _readLocalCopyFromEntry(
          file,
          path,
          key,
          dir,
          base,
          entry,
          stampOnly: !snapshot.entriesFull,
        );
      }
    }
    if (status == LocalCopyStatus.unknown) _localFactsReadUnknown = true;
    _localFactsReadStatusByKey[key] = status;
    _localFactsReadVerdicts[key] = status;
    return status;
  }

  /// Whether a candidate that an earlier read entry left [unknown] must keep
  /// that verdict in this entry.
  ///
  /// A candidate refused by the per-entry verification budget records
  /// [unknown] without having read the disk. Re-verifying it on the next
  /// frame would let rapid rebuilds (for example the tab-switch animation)
  /// grind through the unresolved tail a slice at a time before the
  /// reconciliation notifies, so an unchanged stamp-only snapshot keeps it
  /// unknown until new evidence arrives (a re-listed snapshot, a published
  /// scan, or a precise update supplying or removing facts).
  bool _keepsUnknownVerdict(String key) =>
      _localFactsReadStatusByKey[key] == LocalCopyStatus.unknown;

  /// Resolves a candidate whose snapshot entry exists, from reusable cached
  /// facts or a bounded verification.
  LocalCopyStatus _readLocalCopyFromEntry(
    OfflineFileEntry file,
    String path,
    String key,
    String dir,
    String base,
    _LocalDirEntry entry, {
    required bool stampOnly,
  }) {
    final cached = _localFileFacts[key];
    _LocalFileFacts? facts;
    if (cached != null &&
        cached.length == entry.length &&
        cached.mtimeUs == entry.mtimeUs) {
      // The matching entry vouches for the whole file, header included: a
      // cached WAV header past its age is still answered from memory (no
      // stat, no open) and only the background reconciliation re-reads it.
      // Turning the row unknown here would blink every WAV-backed row each
      // time its header aged out.
      facts = cached;
    }
    if (facts != null) {
      if (!_factsMatchLocalFile(facts, file, base)) {
        return _verifyLocalCopyCandidate(file, path, key, dir, base, facts);
      }
      final ownership = _ownershipInMemory(key, facts);
      switch (ownership) {
        case _LocalFactsOwnership.owned:
          return LocalCopyStatus.exact;
        case _LocalFactsOwnership.notOwned:
          return LocalCopyStatus.missing;
        case _LocalFactsOwnership.needsDisk:
          if (stampOnly && _keepsUnknownVerdict(key)) {
            return LocalCopyStatus.unknown;
          }
          return _verifyLocalCopyOwnership(file, path, key, facts);
      }
    }
    if (stampOnly && _keepsUnknownVerdict(key)) return LocalCopyStatus.unknown;
    return _verifyLocalCopyCandidate(file, path, key, dir, base, null);
  }

  /// Step 6 for a candidate that needs a bounded disk verification.
  ///
  /// [facts] is non-null only when reusable cached facts already failed
  /// exactness; past the budget such a candidate stays [missing] from those
  /// cached facts, while one without facts is [unknown].
  LocalCopyStatus _verifyLocalCopyCandidate(
    OfflineFileEntry file,
    String path,
    String key,
    String dir,
    String base,
    _LocalFileFacts? facts,
  ) {
    if (_localFactsRecheckedCandidates.contains(key) ||
        _localFactsReadVerifyUsed >= RecorderController._localFactsVerifyBudget) {
      if (facts != null && !_factsMatchLocalFile(facts, file, base)) {
        return LocalCopyStatus.missing;
      }
      return LocalCopyStatus.unknown;
    }
    _localFactsReadVerifyUsed++;
    _localFactsRecheckedCandidates.add(key);
    return _verifyLocalFactsOnDisk(file, path, key, dir, base);
  }

  /// Ownership-only verification for matching facts whose record needs a
  /// content fingerprint: no stat, only the ownership check.
  LocalCopyStatus _verifyLocalCopyOwnership(
    OfflineFileEntry file,
    String path,
    String key,
    _LocalFileFacts facts,
  ) {
    if (_localFactsRecheckedCandidates.contains(key) ||
        _localFactsReadVerifyUsed >= RecorderController._localFactsVerifyBudget) {
      return LocalCopyStatus.unknown;
    }
    _localFactsReadVerifyUsed++;
    _localFactsRecheckedCandidates.add(key);
    try {
      return _checkLocalOwnershipRemembering(path, key, facts)
          ? LocalCopyStatus.exact
          : LocalCopyStatus.missing;
    } catch (_) {
      return LocalCopyStatus.unknown;
    }
  }

  /// One bounded synchronous disk verification (a counted stat plus, when the
  /// file is a regular non-empty file, rebuilt facts; a symlink or vanished
  /// file clears the facts and snapshot entry and is missing).
  LocalCopyStatus _verifyLocalFactsOnDisk(
    OfflineFileEntry file,
    String path,
    String key,
    String dir,
    String base,
  ) {
    try {
      _localFileStatCount++;
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
        _localFileFacts.remove(key);
        _stageLocalDirEntry(dir, base, null);
        return LocalCopyStatus.missing;
      }
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
        _localFileFacts.remove(key);
        _stageLocalDirEntry(dir, base, null);
        return LocalCopyStatus.missing;
      }
      final mtimeUs = stat.modified.microsecondsSinceEpoch;
      final facts = _buildLocalFileFacts(path, stat.size, mtimeUs);
      _localFileFacts[key] = facts;
      _stageLocalDirEntry(
        dir,
        base,
        _LocalDirEntry(isFile: true, length: stat.size, mtimeUs: mtimeUs),
      );
      // Keep an in-flight scan from overwriting newer verified facts with an
      // older listing.
      _bumpLocalFactsPreciseSeq(key: key, dir: dir);
      if (!_factsMatchLocalFile(facts, file, base)) {
        return LocalCopyStatus.missing;
      }
      return _checkLocalOwnershipRemembering(path, key, facts)
          ? LocalCopyStatus.exact
          : LocalCopyStatus.missing;
    } catch (_) {
      return LocalCopyStatus.unknown;
    }
  }

  /// [hasLocalExportCopy] over the bounded read path: an exact candidate ends
  /// the row, an unknown candidate counts as not exact.
  bool _readLocalCopyExact(OfflineFileEntry file) {
    final fileId = file.fileId;
    final catalogPath = localPathsByFileId[fileId];
    if (catalogPath == null) return false;
    if (_isCanonicalLocalCopyPath(catalogPath, fileId)) {
      return _readLocalCopy(file, catalogPath) == LocalCopyStatus.exact;
    }
    for (final path in _localCopyCandidates(fileId)) {
      if (_readLocalCopy(file, path) == LocalCopyStatus.exact) return true;
    }
    return false;
  }

  /// One row's aggregated local-copy status: exact wins over unknown, unknown
  /// wins over missing, and a row without candidates is missing.
  LocalCopyStatus _readLocalCopyStatus(OfflineFileEntry file) {
    final fileId = file.fileId;
    final catalogPath = localPathsByFileId[fileId];
    if (catalogPath == null) return LocalCopyStatus.missing;
    if (_isCanonicalLocalCopyPath(catalogPath, fileId)) {
      return _readLocalCopy(file, catalogPath);
    }
    var unknown = false;
    for (final path in _localCopyCandidates(fileId)) {
      final status = _readLocalCopy(file, path);
      if (status == LocalCopyStatus.exact) return LocalCopyStatus.exact;
      if (status == LocalCopyStatus.unknown) unknown = true;
    }
    return unknown ? LocalCopyStatus.unknown : LocalCopyStatus.missing;
  }

  /// Whether [path] is the canonical `<fileId>.opus` file directly inside an
  /// absolute directory. Such a path is its own canonical sibling, so the
  /// candidate list is exactly `[path]`: no file-id split/parse and no sibling
  /// join are needed on the device-tab hot path.
  bool _isCanonicalLocalCopyPath(String path, int fileId) {
    if (!path.endsWith('.opus')) return false;
    final slash = path.lastIndexOf('/');
    if (slash <= 0) return false;
    final start = slash + 1;
    final digitsEnd = path.length - 5;
    if (digitsEnd <= start) return false;
    // Longer than any 64-bit integer: the generic candidate list handles it.
    if (digitsEnd - start > 18) return false;
    if (digitsEnd - start > 1 && path.codeUnitAt(start) == 0x30) return false;
    var value = 0;
    for (var i = start; i < digitsEnd; i++) {
      final unit = path.codeUnitAt(i);
      if (unit < 0x30 || unit > 0x39) return false;
      value = value * 10 + (unit - 0x30);
    }
    return value == fileId;
  }

  int? _readWavDurationMsSync(String path, int length) {
    _localWavHeaderSyncReadCount++;
    RandomAccessFile? input;
    try {
      input = File(path).openSync();
      final header = Uint8List.fromList(
        input.readSync(length < 44 ? length : 44),
      );
      return AudioDuration.wavDurationFromHeader(
        header,
        length,
      )?.inMilliseconds;
    } catch (_) {
      return null;
    } finally {
      try {
        input?.closeSync();
      } catch (_) {}
    }
  }

  /// Runs the bounded Opus probe for one local `.opus`, with a short memory.
  ///
  /// Fail closed: every verdict other than [OpusSampleVerdict.ok] means the
  /// caller must keep the device file / WAV. The memory is keyed by
  /// path+length+mtime and expires, so a rewritten file retries at once and a
  /// still-broken one is not decoded on every pass. An unavailable libopus is
  /// process-wide and only backs off briefly.
  Future<OpusSampleVerdict> _probeOpusSamples(
    String path, {
    int? fileId,
    bool force = false,
  }) async {
    final id = fileId ?? ExportCatalog.fileIdFromPath(path) ?? -1;
    final facts = _localFileFactsFor(path);
    if (facts == null) return OpusSampleVerdict.ioError;
    if (!force) {
      final remembered = _opusSampleMemory.failureFor(
        fileId: id,
        path: path,
        length: facts.length,
        mtimeMs: facts.mtimeMs,
      );
      if (remembered != null) return remembered;
    }
    if (_opusSampleMemory.unavailableBackoffActive) {
      return OpusSampleVerdict.unavailable;
    }
    final probe = opusSampleProbe;
    _opusSampleProbeCount++;
    OpusSampleVerdict verdict;
    try {
      verdict = probe != null
          ? await probe(path)
          : await OpusSampleProbe.check(path);
    } catch (_) {
      verdict = OpusSampleVerdict.ioError;
    }
    if (verdict == OpusSampleVerdict.unavailable) {
      _opusSampleMemory.rememberUnavailable();
    } else {
      _opusSampleMemory.clearUnavailableBackoff();
      if (verdict == OpusSampleVerdict.ok) {
        _opusSampleMemory.forget(
          fileId: id,
          path: path,
          length: facts.length,
          mtimeMs: facts.mtimeMs,
        );
      } else {
        _opusSampleMemory.rememberFailure(
          fileId: id,
          path: path,
          length: facts.length,
          mtimeMs: facts.mtimeMs,
          verdict: verdict,
        );
      }
    }
    return verdict;
  }

  /// The one exactness rule for a local copy of [file].
  ///
  /// Both the synchronous display/confirmation path and the asynchronous
  /// deletion path call this, so they can never disagree. Unknown suffixes and
  /// `.part` files are never a copy (fail closed), and `.opus.bin` stays a raw
  /// undecrypted fallback rather than a playable local recording.
  bool _matchesExactLocalCopy({
    required String name,
    required int length,
    required int? wavDurationMs,
    required OfflineFileEntry file,
  }) {
    // The list size is not a byte count, but `payloadBytes` is: 160 B of
    // payload per reported list unit. A zero-length manifest can never prove
    // a local copy complete.
    if (file.payloadBytes <= 0) return false;
    if (length <= 0) return false;
    if (name.endsWith('.opus.bin')) return false;
    if (name.endsWith('.opus')) {
      // Raw Opus exports are exactly one 160 B frame per 20 ms list unit.
      // A 95 % length is still a truncated recording, so require exact.
      return length == file.payloadBytes;
    }
    if (name.endsWith('.wav')) {
      // A WAV must parse and describe the same audio. An unreadable header
      // (e.g. a 12-byte RIFF/WAVE stub) is incomplete, and one millisecond
      // covers the container rounding.
      return wavDurationMs != null &&
          (wavDurationMs - file.durationMs).abs() <= 1;
    }
    return false;
  }

  /// First local path that is an exact copy of [entry], or null.
  ///
  /// Candidate order is fixed: the claim's take-bound exact path, its mirror
  /// path, the canonical `<id>.opus` beside either, then the catalogue's
  /// preferred path and the canonical `<id>.opus` beside it. The catalogue
  /// exposes only one path per id (`ExportCatalog.newestPathsFirst` prefers
  /// `.wav`), so the canonical `.opus` fallback is what lets a byte-exact copy
  /// survive a bad derived WAV.
  ///
  /// Every candidate is bound to [entry.fileId] through
  /// [ExportCatalog.fileIdFromPath]; a path that names another recording is
  /// never accepted. Claim paths are only considered when the claim still
  /// belongs to this device and pins the manifest being judged.
  ///
  /// [requireExactOpus] is used where the copy authorizes `1A/10` deletion of
  /// the device file: a WAV's duration proves the audio length but not the
  /// device payload bytes, so only a byte-exact `.opus` qualifies there.
  /// No directory is scanned and each call probes at most a handful of paths.
  Future<String?> _resolveCompleteOfflineCopy(
    OfflineFileEntry entry, {
    _OfflineDeleteClaim? claim,
    bool requireExactOpus = false,
  }) async {
    final id = entry.fileId;
    final candidates = <String>[];
    void addPath(String? path) {
      if (path == null || path.isEmpty) return;
      if (ExportCatalog.fileIdFromPath(path) != id) return;
      if (candidates.contains(path)) return;
      candidates.add(path);
    }

    if (claim != null &&
        entry.payloadBytes > 0 &&
        _ownershipMatchesCurrent(claim.deviceId) &&
        claim.manifestBytes == entry.payloadBytes) {
      addPath(claim.exactPath);
      addPath(claim.opusPath);
      addPath(p.join(p.dirname(claim.exactPath), '$id.opus'));
      addPath(p.join(p.dirname(claim.opusPath), '$id.opus'));
    }
    final catalogPath = localPathsByFileId[id];
    addPath(catalogPath);
    if (catalogPath != null) {
      addPath(p.join(p.dirname(catalogPath), '$id.opus'));
    }

    for (final path in candidates) {
      if (requireExactOpus && !p.basename(path).endsWith('.opus')) continue;
      if (await _isCompleteLocalExportFile(entry, path)) return path;
    }
    return null;
  }

  /// Classifies why [path] is not an exact local copy of [file], or null
  /// when it is.
  ///
  /// [device] null checks against the live canonical owner; an explicit
  /// `(id: null)` accepts any ownership; `(id: x)` requires the record to
  /// belong to exactly the key `x` resolves to now (legacy adoption only for
  /// the live owner).
  Future<WifiExportFileStatus?> _localExportCopyProblem(
    OfflineFileEntry file,
    String path, {
    ({String? id})? device,
  }) async {
    // A captured transport owner key (for example the bound Wi-Fi owner of
    // an in-flight transfer) may predate a same-raw-id MAC learn; resolve it
    // through the live ownership map before comparing with the record owner.
    final owner = device == null
        ? _currentOwnershipId
        : _ownershipIdForRawId(device.id);
    final name = p.basename(path);
    if (file.payloadBytes <= 0) return WifiExportFileStatus.missingOrUnusable;
    if (name.endsWith('.opus.bin')) {
      return WifiExportFileStatus.missingOrUnusable;
    }
    if (!name.endsWith('.opus') && !name.endsWith('.wav')) {
      return WifiExportFileStatus.missingOrUnusable;
    }
    final facts = _localFileFactsFor(path);
    if (facts == null) return WifiExportFileStatus.missingOrUnusable;
    if (!_matchesExactLocalCopy(
      name: name,
      length: facts.length,
      wavDurationMs: facts.wavDurationMs,
      file: file,
    )) {
      return WifiExportFileStatus.integrityFailed;
    }
    if (!_exportOwnedByOwner(path, facts, owner)) {
      return WifiExportFileStatus.ownershipUnconfirmed;
    }
    return null;
  }

  /// Whether [path] is a byte- or duration-exact local copy of [file].
  ///
  /// `.opus.bin` is deliberately not accepted: it is only the Wi-Fi raw
  /// fallback for an undecrypted stream, not a playable local recording. A
  /// length-equal ciphertext must trigger a real re-download, never count as
  /// "already exported".
  Future<bool> _isCompleteLocalExportFile(
    OfflineFileEntry file,
    String path, {
    ({String? id})? device,
  }) async => await _localExportCopyProblem(file, path, device: device) == null;

  Future<Directory> _localExportDirectory() => AppPaths.exportsDirectory();

  /// Reloads the local export catalog.
  ///
  /// Returns `false` only when the load threw (the tab then keeps its old rows
  /// and flags `localLibraryLoadFailed`). A scan aborted because a cleanup took
  /// over returns `true`: nothing failed, the old rows are deliberately kept,
  /// and a user pull must not claim the list is stale for that reason.
  Future<bool> _loadLocalExports({bool notify = true}) async {
    // The cleanup owns the catalogue while it runs; a scan started just before
    // must not apply results that would re-add a WAV the cleanup deleted.
    if (_wavCleanupRunning) return true;
    localLibraryLoaded = false;
    localLibraryLoadFailed = false;
    if (notify) notifyListeners();
    int? scanStartSeq;
    String? reservedScanDir;
    int? reservedScanId;
    try {
      // Ownership, pruning and legacy adoption are only meaningful once the
      // index and the persisted device have settled; a scan started earlier
      // waits instead of guessing which recorder owns the library.
      await _exportProvenanceLoaded;
      await _persistedDeviceLoaded;
      final dir = await _localExportDirectory();
      final normalizedDir = p.normalize(p.absolute(dir.path));
      final startSeq = _localFactsPreciseSeq;
      final epoch = _localFactsReconcileEpoch;
      final scanId = ++_localFactsScanCounter;
      _localFactsLatestScanId[normalizedDir] = scanId;
      reservedScanDir = normalizedDir;
      reservedScanId = scanId;
      if (!await dir.exists()) {
        // Nothing under the export directory can still exist; keeping the old
        // registry would make the delete dialog promise a local copy that is
        // gone (and disable the re-download button for a missing file).
        if (_wavCleanupRunning) {
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
        if ((_localFactsDirPreciseSeq[normalizedDir] ?? 0) > startSeq) {
          // A precise create/adopt raced the existence check: keep the
          // current catalogue and let the next read request a reconcile.
          _localFactsLastReconcileAttemptAt = _now();
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
        _exportProvenance.pruneMissing(const {});
        _replaceExportedPaths(const [], factsFromScan: true);
        final published = _publishLocalFactsScan(
          _LocalDirScanResult(
            outcome: _LocalScanOutcome.missing,
            dir: normalizedDir,
          ),
          startSeq,
          scanId,
          epoch,
          dirPreciseOverride: false,
        );
        final now = _now();
        _localFactsLastReconcileAttemptAt = now;
        if (published.published) _localFactsLastReconcileAt = now;
        _wavCleanupLabels.clear();
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      scanStartSeq = startSeq;
      _localFactsActiveScanStarts.add(startSeq);
      final scan = await _scanLocalExportDirectory(
        normalizedDir,
        abort: () => _disposed,
      );
      if (scan.outcome == _LocalScanOutcome.missing) {
        if (_wavCleanupRunning) {
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
        if ((_localFactsDirPreciseSeq[normalizedDir] ?? 0) > startSeq) {
          _localFactsLastReconcileAttemptAt = _now();
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
        _exportProvenance.pruneMissing(const {});
        _replaceExportedPaths(const [], factsFromScan: true);
        final published = _publishLocalFactsScan(
          _LocalDirScanResult(
            outcome: _LocalScanOutcome.missing,
            dir: normalizedDir,
          ),
          startSeq,
          scanId,
          epoch,
          dirPreciseOverride: false,
        );
        final now = _now();
        _localFactsLastReconcileAttemptAt = now;
        if (published.published) _localFactsLastReconcileAt = now;
        _wavCleanupLabels.clear();
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      if (scan.outcome == _LocalScanOutcome.listError) {
        throw FileSystemException(
          'cannot list local export directory',
          dir.path,
        );
      }
      if (scan.outcome == _LocalScanOutcome.aborted) {
        localLibraryLoaded = true;
        if (notify && !_disposed) notifyListeners();
        return true;
      }
      final scanHook = localExportScanHook;
      if (scanHook != null) await scanHook();
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      final changed = scan.outcome != _LocalScanOutcome.listed;
      _LocalScanFacts? scanFacts;
      if (!changed) {
        scanFacts = await _buildScanFacts(scan);
        if (_wavCleanupRunning) {
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
      }
      final paths = scan.entryPaths;
      // A scan is the catalog's source of truth, not a union: a recording
      // deleted outside the app must stop showing as "已下载". Entries the scan
      // did not see are kept only while their file still exists (a live stream
      // or a WAV conversion may have registered one while the directory was
      // being read).
      final scanned = paths.toSet();
      final kept = <String>[];
      final unseen = <String>[
        for (final path in exportedPaths)
          if (!scanned.contains(path)) path,
      ];
      for (
        var start = 0;
        start < unseen.length;
        start += RecorderController._localFactsScanYieldEntries
      ) {
        final end = start + RecorderController._localFactsScanYieldEntries <
                unseen.length
            ? start + RecorderController._localFactsScanYieldEntries
            : unseen.length;
        final chunk = unseen.sublist(start, end);
        final exists = await Future.wait(
          chunk.map(_exportPathStillExists),
        );
        for (var i = 0; i < chunk.length; i++) {
          if (exists[i]) kept.add(chunk[i]);
        }
        await Future<void>.delayed(Duration.zero);
      }
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      final catalogPaths = <String>[];
      for (final path in <String>[...kept, ...paths]) {
        final key = _localFactsKey(path);
        if ((_localFactsPreciseSeqByPath[key] ?? 0) > startSeq &&
            !_localFileFacts.containsKey(key)) {
          // A precise removal during the scan is never resurrected.
          continue;
        }
        catalogPaths.add(path);
      }
      // Keep provenance for every path that is still part of the catalogue
      // (scanned or kept), including paths registered while the listing ran.
      _exportProvenance.pruneMissing(catalogPaths.toSet());
      if (!changed) {
        await _adoptLegacyCatalogPaths(
          catalogPaths,
          scannedFacts: scanFacts!.factsByPath,
        );
        if (_wavCleanupRunning) {
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
        // Files whose record differs from disk only in mtime are proven by
        // content here, in yielding slices, so the list is decided when it
        // first appears instead of spending one read's verification budget.
        final scannedFactsByKey = scanFacts.factsByPath;
        await _proveRecordedOwnership(
          catalogPaths,
          (key) => scannedFactsByKey[key],
          _localFactsInventory(),
          stopped: () => _disposed,
        );
        if (_wavCleanupRunning) {
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
      }
      final publishResult = _publishLocalFactsScan(
        scan,
        startSeq,
        scanId,
        epoch,
        scanFacts: scanFacts,
      );
      _replaceExportedPaths(catalogPaths, factsFromScan: true);
      final now = _now();
      _localFactsLastReconcileAttemptAt = now;
      if (publishResult.published) _localFactsLastReconcileAt = now;
      final wavIds = paths
          .where((path) => path.endsWith('.wav'))
          .map(ExportCatalog.fileIdFromPath)
          .whereType<int>()
          .toSet();
      final markerLabels = await _readWavCleanupMarkers(dir, paths, wavIds);
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      // A marker whose Opus bytes still match re-applies the deleted WAV's
      // label. Catalogue loading deliberately performs no `.opus → .wav`
      // pre-generation: WAV is not required for playback/share/duration,
      // automatic WAV only belongs to the finalize/pull/Wi-Fi paths while
      // `autoGenerateWav` is on, and the explicit export is triggered by
      // `exportLocalAsWav`.
      _wavCleanupLabels.removeWhere((id, _) => !markerLabels.containsKey(id));
      for (final entry in markerLabels.entries) {
        if (entry.value.isNotEmpty) {
          _wavCleanupLabels[entry.key] = entry.value;
        } else {
          _wavCleanupLabels.remove(entry.key);
        }
      }
      localLibraryLoaded = true;
      if (notify) notifyListeners();
      return true;
    } catch (error) {
      debugPrint('[Exports] load local catalog failed: $error');
      // The tab must leave its loading state and show a retryable failure
      // instead of claiming the library is empty.
      localLibraryLoaded = true;
      localLibraryLoadFailed = true;
      if (notify) notifyListeners();
      return false;
    } finally {
      final registered = scanStartSeq;
      if (registered != null) _unregisterLocalFactsScanStart(registered);
      // A load that returns or throws without publishing its scan does not
      // own the directory: release the reservation so an earlier in-flight
      // scan may still publish instead of being skipped as superseded.
      final reservedDir = reservedScanDir;
      final reservedId = reservedScanId;
      if (reservedDir != null &&
          reservedId != null &&
          _localFactsLatestScanId[reservedDir] == reservedId &&
          (_localFactsPublishedScanId[reservedDir] ?? 0) != reservedId) {
        _localFactsLatestScanId.remove(reservedDir);
      }
    }
  }

  /// Whether a catalogue path the latest scan did not see still exists on
  /// disk; an I/O error counts as gone (the scan is the catalogue's source of
  /// truth).
  Future<bool> _exportPathStillExists(String path) async {
    try {
      return await File(path).exists();
    } catch (_) {
      return false;
    }
  }

  /// Returns `{fileId: wavLabel}` for Opus-only ids whose cleanup marker still
  /// matches the current Opus fingerprint.
  Future<Map<int, String>> _readWavCleanupMarkers(
    Directory exportsDirectory,
    Iterable<String> paths,
    Set<int> wavIds,
  ) async {
    final opusPathsById = <int, List<String>>{};
    for (final path in paths) {
      if (!path.endsWith('.opus')) continue;
      final id = ExportCatalog.fileIdFromPath(path);
      if (id == null || wavIds.contains(id)) continue;
      (opusPathsById[id] ??= <String>[]).add(path);
    }
    if (opusPathsById.isEmpty) return const {};
    final markerDirectory = Directory(
      p.join(exportsDirectory.path, WavCleanupMarkerStore.directoryName),
    );
    try {
      if (!await markerDirectory.exists()) return const {};
    } catch (_) {
      // Fall through to the per-id reads, which fail closed on I/O errors.
    }
    final store = WavCleanupMarkerStore(exportsDirectory);
    final verified = <int, String>{};
    for (final entry in opusPathsById.entries) {
      // The cleanup rule also requires exactly one Opus for the id.
      if (entry.value.length != 1) continue;
      final opusPath = entry.value.single;
      final marker = await store.read(entry.key);
      if (marker == null) continue;
      final fingerprint = await WavCleanup.readOpusFingerprint(File(opusPath));
      if (fingerprint == null || !marker.matches(fingerprint)) continue;
      verified[entry.key] = p.basename(opusPath) == '${entry.key}.opus'
          ? marker.wavLabel
          : '';
    }
    return verified;
  }

  void _rememberFailedBackgroundWavConversion(String path) {
    try {
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.file) return;
      _failedBackgroundWavConversions[path] = _FailedWavConversion(
        fileId: ExportCatalog.fileIdFromPath(path),
        length: stat.size,
        modified: stat.modified,
      );
    } catch (_) {
      // The source vanished while failing; there is nothing to remember.
      _failedBackgroundWavConversions.remove(path);
    }
  }

  void _forgetFailedBackgroundWavConversion(int fileId) {
    _failedBackgroundWavConversions.removeWhere(
      (_, failure) => failure.fileId == fileId,
    );
  }

  /// Reserves [target] with an exclusive zero-byte create.
  ///
  /// Returns `false` only for `EEXIST` (the name is taken); every other
  /// filesystem error is rethrown so it fails its own item instead of walking
  /// the candidate list as if the name were free.
  Future<bool> _reserveExclusive(File target) async {
    try {
      await target.create(exclusive: true);
      return true;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == RecorderController._eexistErrno) return false;
      rethrow;
    }
  }

  /// Reserves a unique sibling scratch file next to [target] and records it
  /// in [created] so a failed item can remove it.
  Future<File> _reserveTempNear(File target, List<String> created) async {
    for (var attempt = 0; attempt < RecorderController._maxTempCandidates; attempt++) {
      final candidate = File(
        attempt == 0 ? '${target.path}.tmp' : '${target.path}.tmp.$attempt',
      );
      if (!await _reserveExclusive(candidate)) continue;
      created.add(candidate.path);
      return candidate;
    }
    throw StateError(AppL10n.current.localLibraryTempFileCreateFailed);
  }

  /// Copies [source] onto the already-reserved [targetPath] through a unique
  /// scratch file. The placeholder at [targetPath] is replaced only by the
  /// final rename; a failed copy leaves no half-written user-visible file.
  Future<void> _copyFileAtomically(
    File source,
    String targetPath,
    List<String> created,
  ) async {
    final temp = await _reserveTempNear(File(targetPath), created);
    try {
      await source.copy(temp.path);
      await temp.rename(targetPath);
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  /// Writes [text] onto the already-reserved [target] through a unique
  /// scratch file, with the same rename-over-placeholder contract as
  /// [_copyFileAtomically].
  Future<void> _writeTextAtomically(
    File target,
    String text,
    List<String> created,
  ) async {
    final temp = await _reserveTempNear(target, created);
    try {
      await temp.writeAsString(text, flush: true);
      await temp.rename(target.path);
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Removes the products of one failed save/share, newest first.
  ///
  /// Only paths inside [root] are touched: the source recording and anything
  /// outside the selected destination/share directory are never deleted.
  Future<void> _rollbackProducts(List<String> created, Directory root) async {
    final base = p.absolute(root.path);
    for (final path in created.reversed) {
      if (!p.isWithin(base, p.absolute(path))) continue;
      await _deleteQuietly(File(path));
    }
  }

  /// Lists [dirPath] once for an explicit-delete batch and proves the batch can
  /// unlink from it.
  ///
  /// `Directory.list` needs read permission only: a directory with mode
  /// `0600`, `0400` or `0640` still yields its entry names, while nothing
  /// inside can be stat'ed, opened or unlinked, and `File.delete()` reports
  /// `PathNotFoundException` for a file that is still there. Draining the
  /// listing therefore exercises search access: a missing directory still
  /// throws [PathNotFoundException] (stale row), and mode `0300` (write+search,
  /// no readdir) throws [PathAccessException] (listing refusal). The listing
  /// also supplies the batch's directory index, so the caller never lists the
  /// same directory again. Only first-level [File] entries are returned:
  /// symlinks and subdirectories never enter the delete set.
  ///
  /// The stat then requires a real directory with at least one write bit
  /// (`0x92`) and one search/execute bit (`0x49`); `0600`/`0400`/`0640` (no
  /// search) and `0500` (no write) fail here with a
  /// [_ExportDirectoryNotWritableException] before any unlink. Deliberately no
  /// probe entry is created, so a directory whose ACL allows
  /// `add_subdirectory` but denies `delete_child` cannot leave a
  /// `.delete-probe*` behind.
  Future<List<String>> _listExportDirectoryForDelete(String dirPath) async {
    _exportDirectoryListCount++;
    final entryPaths = <String>[];
    await for (final entity in Directory(dirPath).list(followLinks: false)) {
      if (entity is File) entryPaths.add(entity.path);
    }
    final stat = await FileStat.stat(dirPath);
    final mode = stat.mode;
    final anyWrite = (mode & 0x92) != 0;
    final anyExec = (mode & 0x49) != 0;
    if (stat.type != FileSystemEntityType.directory || !anyWrite || !anyExec) {
      throw _ExportDirectoryNotWritableException(
        'local export directory is not writable/searchable '
        '(mode=0o${mode.toRadixString(8)})',
        dirPath,
      );
    }
    return entryPaths;
  }

  /// Groups one listed directory's entries by file id and stem for the
  /// explicit-delete precheck.
  ///
  /// A directory selected many times is still listed once: this index holds
  /// every supported first-level file per parsed id and every App-owned
  /// first-level file per id and stem, lazily caching recorded identities.
  _ExportDirDeleteIndex _buildExportDirDeleteIndex(
    String dirPath,
    List<String> entryPaths,
  ) {
    final byFileId = <int, List<String>>{};
    final byIdStem = <int, Map<String, List<String>>>{};
    for (final entityPath in entryPaths) {
      final id = ExportCatalog.fileIdFromPath(entityPath);
      if (id == null) continue;
      if (ExportCatalog.isSupportedExportPath(entityPath)) {
        byFileId.putIfAbsent(id, () => <String>[]).add(entityPath);
      }
      final name = p.basename(entityPath);
      if (!LocalExportDerivatives.isOwnedName(name, id)) continue;
      final stem = _exportStemForName(name, id);
      if (stem == null) continue;
      byIdStem
          .putIfAbsent(id, () => <String, List<String>>{})
          .putIfAbsent(stem, () => <String>[])
          .add(entityPath);
    }
    return _ExportDirDeleteIndex(
      dirPath: dirPath,
      byFileId: byFileId,
      byIdStem: byIdStem,
      stemIdentity: (stem) => _exportStemIdentity(dirPath, stem),
    );
  }

  /// All first-level App-written names belonging to [path]/[id] that are the
  /// same recording as the selected path, resolved from [index] with memory
  /// lookups only.
  ///
  /// The scan is deliberately non-recursive: `.quarantine/` and
  /// `.wav-cleanup/` are subdirectories, so their contents can never be
  /// reached. The deterministic names are also added, including the selected
  /// stem's labelled derivatives (`<stem>.ogg` etc.), so the set does not
  /// depend on which names happened to exist during the listing.
  ///
  /// Identity filter: the selected path and every artifact of its own stem
  /// always belong to it; another stem's id-owned artifact is removed only
  /// when it carries the same identity (both legacy/unrecorded, or the same
  /// recorded identity). A deleted path must never take a differently
  /// recorded same-id sibling with it.
  ///
  /// Also returns [sameIdSupported]: the on-disk first-level files of this id
  /// with a supported catalogue name seen in the listing (regardless of
  /// identity), so a surviving sibling can become the id's row again after
  /// its preferred entry was deleted.
  ///
  /// `isSupportedExportPath` accepts any run of digits, but an oversized run
  /// makes `fileIdFromPath` return null. There is no id whose derivatives
  /// could be matched, so only [path] is returned. The caller lists and checks
  /// every selected directory before resolving, so an unreadable or missing
  /// directory still refuses the whole batch before anything is revoked or
  /// deleted. It never widens the delete set beyond [LocalExportDerivatives].
  ({Set<String> candidates, Set<String> sameIdSupported})
  _resolveLogicalPathsForExplicitDelete(
    String path,
    int? id,
    String dirPath,
    _ExportDirDeleteIndex index,
  ) {
    final candidates = <String>{path};
    if (id == null) {
      return (candidates: candidates, sameIdSupported: const <String>{});
    }
    final selectedStem = _exportStemForName(p.basename(path), id);
    final selectedIdentity = _exportIdentityOfPath(path);
    final stems = index.byIdStem[id];
    if (stems != null) {
      final selectedStemEntries = selectedStem == null
          ? null
          : stems[selectedStem];
      if (selectedStemEntries != null) candidates.addAll(selectedStemEntries);
      final sameIdentityStems =
          index.stemsByIdentityFor(id)[selectedIdentity] ?? const <String>{};
      for (final stem in sameIdentityStems) {
        final entries = stems[stem];
        if (entries != null) candidates.addAll(entries);
      }
    }
    bool belongsToSelection(String candidate) {
      if (candidate == path) return true;
      final stem = _exportStemForName(p.basename(candidate), id);
      if (stem == null || stem == selectedStem) return true;
      return selectedIdentity == index.stemIdentityOf(stem);
    }

    for (final name in LocalExportDerivatives.explicitDeleteNames(
      p.basename(path),
      id,
    )) {
      final candidate = p.join(dirPath, name);
      if (belongsToSelection(candidate)) candidates.add(candidate);
    }
    return (
      candidates: candidates,
      sameIdSupported: index.sameIdSupportedFor(id),
    );
  }

  /// Stem of an App-written artifact name (`<stem>.opus`, `<stem>.wav`, its
  /// numbered attempt temps and scratch), or null when [name] is not an owned
  /// artifact of [id]. Mirrors the suffix rules of [LocalExportDerivatives].
  String? _exportStemForName(String name, int id) {
    if (!LocalExportDerivatives.isOwnedName(name, id)) return null;
    for (final suffix in _ownedArtifactSuffixes) {
      if (name.endsWith(suffix)) {
        return name.substring(0, name.length - suffix.length);
      }
    }
    final temp =
        _ownedOggTempSuffix.firstMatch(name) ??
        _ownedOpusPartTempSuffix.firstMatch(name) ??
        _ownedWavPartTempSuffix.firstMatch(name);
    if (temp == null) return null;
    return name.substring(0, temp.start);
  }

  /// Recorded identity of [path], or 0 when the path is legacy/unrecorded.
  int _exportIdentityOfPath(String path) =>
      _exportProvenance.recordFor(path)?.identity ?? 0;

  /// Identity that owns [stem]: its canonical `.opus` record first, else its
  /// `.wav` record; an unrecorded stem is legacy (0). Never reads the identity
  /// of another recording.
  int _exportStemIdentity(String dirPath, String stem) {
    final base = p.join(dirPath, stem);
    final opus = _exportProvenance.recordFor('$base.opus');
    if (opus != null) return opus.identity;
    final wav = _exportProvenance.recordFor('$base.wav');
    if (wav != null) return wav.identity;
    return 0;
  }

  /// Deletes the old stem's `.ogg` cache after a successful rename.
  ///
  /// Sidecars are regenerable; moving them would need a second no-replace
  /// reservation after the main rename and could not be rolled back. Deleting
  /// is best effort and never changes the rename result. A `.wav` rename owns
  /// no sidecar, so it does not touch the sibling `.opus` cache.
  Future<void> _deleteStaleSidecarsForRename(
    String dirPath,
    String oldName,
  ) async {
    final stems = LocalExportDerivatives.sidecarStemsForSource(oldName);
    if (stems.isEmpty) return;
    // The plain cache and its `.tmp` scratch have deterministic names, so they
    // are removed even when the directory cannot be listed. Each delete is
    // best effort: one failure cannot skip the others or fail the rename.
    for (final stem in stems) {
      final ogg = p.join(dirPath, '$stem.ogg');
      await _deleteQuietly(File(ogg));
      if (!File(ogg).existsSync()) {
        _exportProvenance.forget(ogg);
        _localFactsPreciseRemove(ogg);
      }
      final oggTmp = p.join(dirPath, '$stem.ogg.tmp');
      await _deleteQuietly(File(oggTmp));
      if (!File(oggTmp).existsSync()) {
        _exportProvenance.forget(oggTmp);
        _localFactsPreciseRemove(oggTmp);
      }
    }
    try {
      _exportDirectoryListCount++;
      await for (final entity in Directory(dirPath).list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (stems.any(
          (stem) => LocalExportDerivatives.isSidecarForStem(name, stem),
        )) {
          await _deleteQuietly(entity);
          if (!File(entity.path).existsSync()) {
            _exportProvenance.forget(entity.path);
            _localFactsPreciseRemove(entity.path);
          }
        }
      }
    } on FileSystemException {
      // Only the numbered `.ogg.tmp.N` scratch names need the listing; the
      // deterministic names above are already gone, and the cache rebuilds on
      // the next play.
    }
  }

  Future<bool> _sameFile(String a, String b) async {
    try {
      return await FileSystemEntity.identical(a, b);
    } on FileSystemException {
      return false;
    }
  }

  /// True when [a] and [b] sit in the same directory and their base names
  /// differ only by case. A hard link to the same inode under a different
  /// name fails this test, so it can never take the case-only path.
  bool _isSameNameIgnoringCase(String a, String b) {
    if (p.dirname(a) != p.dirname(b)) return false;
    final nameA = p.basename(a);
    final nameB = p.basename(b);
    return nameA != nameB && nameA.toLowerCase() == nameB.toLowerCase();
  }

  /// Moves [source] onto [targetPath] without ever replacing a different
  /// file.
  ///
  /// A case-only rename of the same inode is the documented exception. For
  /// every other rename a zero-byte target is reserved with `exclusive: true`
  /// before calling `rename`; `File.rename` deletes an existing target first,
  /// so the reservation closes the exists()-then-rename TOCTOU window. A
  /// failed rename removes the reservation again.
  Future<String?> _renameNoReplace(
    File source,
    String targetPath, {
    required bool caseOnly,
  }) async {
    final l = AppL10n.current;
    if (caseOnly) {
      // Re-check the inode and the case-only shape right before the exception;
      // the target may have been replaced since the pre-check.
      if (!await _sameFile(source.path, targetPath) ||
          !_isSameNameIgnoringCase(source.path, targetPath)) {
        return l.batchRenameFileExists;
      }
      try {
        await source.rename(targetPath);
        return null;
      } on FileSystemException {
        return l.batchRenameFailedUnknown;
      }
    }

    final target = File(targetPath);
    try {
      await target.create(exclusive: true);
    } on FileSystemException catch (error) {
      // EEXIST (errno 17 on macOS/Linux) is the only code that means the
      // target name is taken. EACCES/EPERM/ENOSPC/ENOTDIR/EISDIR are real
      // filesystem failures and must not be misreported as a name conflict.
      if (error.osError?.errorCode == RecorderController._eexistErrno) {
        return l.batchRenameFileExists;
      }
      return l.batchRenameFailedUnknown;
    }
    try {
      await source.rename(targetPath);
      return null;
    } catch (_) {
      try {
        await target.delete();
      } catch (_) {}
      return l.batchRenameFailedUnknown;
    }
  }

  /// Replaces the whole catalog after a rename or delete.
  ///
  /// The incremental [_registerExportedPaths] fast path only rebuilds
  /// [localPathsByFileId] when at least one path is new; re-registering a list
  /// that was pruned in place looks "already known" and would leave the deleted
  /// file id mapped, so device rows keep claiming a local copy. Clearing both
  /// first makes the rebuild unconditional.
  ///
  /// [localPathsByFileId] must stay the exact `{fileId: path}` projection of
  /// [exportedPaths]: [recordingView] treats a map miss as "no local copy" and
  /// does not scan the list. Keep this clear-then-register pair intact.
  ///
  /// With [factsFromScan] the scan that just published the catalogue already
  /// owns the directory stamp and facts for the added paths, so no per-path
  /// event-path stat or directory refresh is issued here; a second stamp read
  /// could capture a later stamp against earlier entries. Fact-file updates
  /// are still applied to [localFileFacts] directly.
  void _replaceExportedPaths(
    Iterable<String> paths, {
    bool factsFromScan = false,
  }) {
    final previous = exportedPaths.toSet();
    final next = paths.toList();
    final nextSet = next.toSet();
    final added = nextSet.difference(previous);
    final removed = previous
        .difference(nextSet)
        .where((path) => !_preservedExportPaths.contains(path))
        .toList();
    exportedPaths = [];
    localPathsByFileId.clear();
    _registeredLivePath = null;
    _registerExportedPaths(next, recordAdded: false);
    _debugAssertLocalPathIndex();
    for (final path in removed) {
      _localFactsPreciseRemove(path);
    }
    if (!factsFromScan) {
      for (final path in added) {
        _localFactsPreciseRecordFile(path);
      }
      final affectedDirs = <String>{
        for (final path in added) _localFactsPathOf(path).dir,
        for (final path in removed) _localFactsPathOf(path).dir,
      };
      if (affectedDirs.isNotEmpty) {
        _localFactsPreciseRefreshDirs(affectedDirs);
      }
    }
  }

  /// Registers newly exported paths; called when a new export path is first
  /// seen (rename/delete paths go through [_replaceExportedPaths]).
  ///
  /// Callers that remove paths must use [_replaceExportedPaths] instead.
  ///
  /// When a fresh path arrives, [exportedPaths] and [localPathsByFileId] are
  /// fully rebuilt together so the map is always the `{fileId: path}`
  /// projection of the catalog. Do not update either side alone.
  ///
  /// A genuinely fresh path records its disk facts precisely (unless
  /// [recordAdded] is false, used by [_replaceExportedPaths] which hooks its
  /// own added/removed set) and refreshes the directory stamp once, so the
  /// next read reuses the snapshot instead of re-listing.
  void _registerExportedPaths(
    Iterable<String> paths, {
    bool recordAdded = true,
  }) {
    // Rebuilding the ordered catalog when the path is already listed is pure
    // overhead, so only the first sighting of a path pays for the sort/map
    // rebuild. The realtime caller already filters to first sightings; this
    // stays as a defensive fast path for every other caller.
    final live = exportedPaths.toSet();
    final fresh = <String>[];
    for (final path in paths) {
      if (live.add(path)) fresh.add(path);
    }
    if (fresh.isNotEmpty) {
      exportedPaths = ExportCatalog.newestPathsFirst([
        ...exportedPaths,
        ...fresh,
      ], rank: _exportPathRank);
      localPathsByFileId.clear();
      for (final path in exportedPaths) {
        final id = ExportCatalog.fileIdFromPath(path);
        if (id != null) localPathsByFileId[id] = path;
      }
      // The rebuild above is the only point where a 50 Hz caller can drift the
      // two apart; after the first sighting this never runs again, so the
      // assert is per-session, not per-slice.
      _debugAssertLocalPathIndex();
    }
    _localDurations.removeWhere(
      (path, _) =>
          !live.contains(path) && !_preservedExportPaths.contains(path),
    );
    // Dropped from the catalogue means deleted, renamed or quarantined; drop
    // its cached facts too. A path that is still listed keeps its entry and is
    // re-validated by length+mtime on every use.
    final liveKeys = <String>{for (final path in live) _localFactsKey(path)};
    final preservedKeys = <String>{
      for (final path in _preservedExportPaths) _localFactsKey(path),
    };
    _localFileFacts.removeWhere(
      (key, _) => !liveKeys.contains(key) && !preservedKeys.contains(key),
    );
    if (recordAdded && fresh.isNotEmpty) {
      for (final path in fresh) {
        _localFactsPreciseRecordFile(path);
      }
      final dirs = <String>{
        for (final path in fresh) _localFactsPathOf(path).dir,
      };
      if (dirs.isNotEmpty) _localFactsPreciseRefreshDirs(dirs);
    }
    // Keep the cached local size fresh without blocking the caller.
    _scheduleLocalStorageRefresh();
  }

  /// Debug-only check that [localPathsByFileId] is the exact
  /// `{fileId: path}` projection of [exportedPaths].
  ///
  /// [recordingView] resolves a fileId-only row from the map alone, so a drift
  /// would silently present a real local copy as "not downloaded". The
  /// comparison deliberately uses [ExportCatalog.fileIdFromPath] directly —
  /// the same parser the rebuild uses and the one [fileIdFromPath] delegates
  /// to. If that delegation ever gains a different parser, this premise is
  /// broken and the assert must be revisited, not removed.
  ///
  /// Cost is O(E) and only paid when the catalog is rebuilt (first sighting of
  /// a live path, rename or delete), never on the [recordingView] hot path.
  void _debugAssertLocalPathIndex() {
    assert(
      () {
        final expected = <int, String>{};
        for (final path in exportedPaths) {
          final id = ExportCatalog.fileIdFromPath(path);
          if (id != null) expected[id] = path;
        }
        if (expected.length != localPathsByFileId.length) return false;
        for (final entry in expected.entries) {
          if (localPathsByFileId[entry.key] != entry.value) return false;
        }
        return true;
      }(),
      'localPathsByFileId must stay the {fileId: path} projection of '
      'exportedPaths; rebuild them together via _registerExportedPaths / '
      '_replaceExportedPaths.',
    );
  }

  Future<void> _loadLocalDuration(String path) async {
    try {
      final value = await AudioDuration.read(path);
      if (value != null && exportedPaths.contains(path)) {
        _localDurations[path] = value;
        notifyListeners();
      }
    } finally {
      _durationLoads.remove(path);
    }
  }

  /// Automatic `.opus → .wav` generation for a finished recording.
  ///
  /// All production finalize/pull/Wi-Fi call sites go through this policy
  /// gate: with [autoGenerateWav] off the raw `.opus` is returned unchanged
  /// and no derivative is created. The explicit "导出为 WAV" action calls
  /// [_convertExportToWav] directly, so it is never gated by this flag.
  Future<String> _autoConvertExportToWav(
    String path, {
    bool register = true,
    bool background = false,
    List<String>? conversionFailures,
    int? takeToken,
  }) async {
    if (!autoGenerateWav) return path;
    return _convertExportToWav(
      path,
      register: register,
      background: background,
      conversionFailures: conversionFailures,
      takeToken: takeToken,
    );
  }

  /// Converts a raw `.opus` export to a playable WAV.
  ///
  /// [takeToken] tags a live final's conversion with the take that owns the
  /// bytes. It is deliberately optional: offline pulls carry no identity and
  /// keep their historical behaviour. The take token, the source file id's
  /// fresh-open epoch (see [RealtimeBleStream.freshOpenEpochForFile]) and the
  /// `.opus` source record `(identity, sourceVersion, sourceBytes)` are all
  /// captured before the first await and re-checked after the last one. A WAV
  /// whose captured source is no longer the current `.opus` version (another
  /// take, a resumed append, a same-length replacement recording) is
  /// quarantined instead of registered — it can never become the preferred
  /// artifact or beat the complete `.opus` in the catalogue. The old bytes are
  /// kept: quarantine renames, it never deletes.
  Future<String> _convertExportToWav(
    String path, {
    bool register = true,
    bool background = false,
    List<String>? conversionFailures,
    int? takeToken,
  }) async {
    if (!path.endsWith('.opus')) return path;
    final id = ExportCatalog.fileIdFromPath(path);
    final wavPath = '${path.substring(0, path.length - '.opus'.length)}.wav';
    final startEpoch = id == null ? 0 : _realtime.freshOpenEpochForFile(id);
    // Capture the source recording before the first await: a conversion may
    // publish only while the `.opus` it read is still the current version.
    final source = _exportProvenance.recordFor(path);
    final capturedIdentity = source?.identity ?? 0;
    final capturedVersion = source?.sourceVersion ?? 1;
    var capturedBytes = source?.sourceBytes ?? 0;
    if (source == null) {
      try {
        capturedBytes = File(path).lengthSync();
      } catch (_) {
        capturedBytes = 0;
      }
    }
    // Re-read live state and provenance, never a cached copy: the epoch lives
    // in the stream, the owner may have been replaced by a newer take, and the
    // source version advances as soon as a resumed take appends frames.
    bool stillCurrent(ExportProvenanceRecord? now) {
      if (id != null) {
        if (_realtime.freshOpenEpochForFile(id) != startEpoch) return false;
        if (takeToken != null &&
            _realtime.hasTakeTokenForFile(id) &&
            _realtime.takeTokenForFile(id) != takeToken) {
          return false;
        }
      }
      if (capturedIdentity == 0) return now == null || now.identity == 0;
      return now != null &&
          now.identity == capturedIdentity &&
          now.sourceVersion == capturedVersion &&
          now.sourceBytes == capturedBytes;
    }

    if (takeToken != null) {
      final owner = id == null ? null : _realtime.takeTokenForFile(id);
      if (owner != null && owner != takeToken) {
        debugPrint(
          '[Exports] skip stale WAV conversion for ${p.basename(path)}: '
          'file id now belongs to another take',
        );
        return path;
      }
    }
    await _settleStaleConversion(
      path,
      startEpoch,
      takeToken,
      capturedIdentity,
      capturedVersion,
      capturedBytes,
    );
    final existing = _wavConversions[path];
    final ownsConversion = existing == null;
    if (ownsConversion &&
        startEpoch > 0 &&
        _wavArtifactEpochs[wavPath] != startEpoch &&
        await File(wavPath).exists()) {
      // A `<id>.wav` this epoch did not produce belongs to the previous take
      // (or to an older process). Move it out of the way before the converter
      // deletes/renames over the path. A shared conversion is never quarantined
      // this way: its own output may have just been renamed into place.
      await _quarantineStaleExport(wavPath);
    }
    final conversion =
        existing ??
        _WavConversion(
          _wavConverter(path),
          startEpoch,
          takeToken,
          identity: capturedIdentity,
          sourceVersion: capturedVersion,
          sourceBytes: capturedBytes,
        );
    if (ownsConversion) {
      _wavConversions[path] = conversion;
    }
    try {
      final producedPath = await conversion.future;
      final currentRecord = _exportProvenance.recordFor(path);
      if (!stillCurrent(currentRecord)) {
        // The source this conversion read is no longer the current `.opus`
        // version (same-length replacement, resumed append, another take):
        // the WAV describes superseded bytes. Keep it out of the catalogue
        // (quarantine, never delete the only derived copy).
        await _quarantineStaleExport(producedPath);
        return path;
      }
      // Record which source version the WAV was converted from, so rank only
      // prefers it while that source is still current.
      final basis = capturedIdentity == 0 ? (currentRecord ?? source) : source;
      _recordConvertedDerivative(
        producedPath,
        basis: basis,
        identity: capturedIdentity,
        sourceVersion: capturedVersion,
        sourceBytes: capturedBytes,
      );
      // The WAV exists even when the caller registers it itself.
      _localFactsPreciseRecordFile(producedPath);
      _localFactsPreciseRefreshDirs(<String>{
        p.dirname(_localFactsKey(producedPath)),
      });
      // Re-rank the catalogue: a current WAV ties its `.opus` and wins the
      // tie, while a stale or absent WAV leaves the `.opus` preferred.
      _replaceExportedPaths(
        register
            ? <String>[...exportedPaths, producedPath]
            : exportedPaths.toList(),
      );
      if (register) {
        if (_errorSource == M.preparePlaybackFailed ||
            (_errorSource == null &&
                errorMessage == '无法准备播放，录音已保留，请重试')) {
          _setErrorText(null);
        }
        notifyListeners();
      }
      // The file exists even when the caller registers it itself.
      _wavArtifactEpochs[producedPath] = startEpoch;
      _failedBackgroundWavConversions.remove(path);
      return producedPath;
    } catch (error) {
      // The exception is diagnosis, not user copy. Persist it through
      // [logAppError] (release builds append to the shared app/helper log) and
      // keep every caller-facing field to a file name plus a fixed reason and
      // one action: `StateError`, `Bad state`, stack traces and directories
      // must never reach errorMessage / exportProgress.error.
      logAppError('WAV 转码失败 $path', error);
      final failure = p.basename(path);
      if (background) {
        // No production caller uses this branch after catalogue pre-generation
        // was removed. If one returns, a background conversion must not turn a
        // corrupt file into a repeating user-visible error or overwrite an
        // unrelated message; remember the exact bytes so a retry can skip
        // them. The raw exception is already in the log.
        _rememberFailedBackgroundWavConversion(path);
      }
      if (conversionFailures != null) {
        conversionFailures.add(failure);
      } else if (!background) {
        _setError(M.preparePlaybackFailed);
        notifyListeners();
      }
      return path;
    } finally {
      if (ownsConversion) {
        if (identical(_wavConversions[path], conversion)) {
          _wavConversions.remove(path);
        }
        // Only the creator settles the waiters: a caller that shared this
        // conversion must not complete it a second time.
        conversion.settle();
      }
    }
  }

  /// Records which source version a converted WAV came from.
  ///
  /// The source `.opus` record is never re-read here: a conversion is only
  /// current against the `(identity, sourceVersion, sourceBytes)` captured
  /// before its first await, and rank compares the WAV record against exactly
  /// those values. An invalid derivative is skipped — `sourceBytes <= 0` or
  /// `bytes <= 0` would make the whole persisted index fail validation.
  void _recordConvertedDerivative(
    String producedPath, {
    required ExportProvenanceRecord? basis,
    required int identity,
    required int sourceVersion,
    required int sourceBytes,
  }) {
    if (sourceBytes <= 0) return;
    LocalFileFingerprint? fingerprint;
    try {
      final length = File(producedPath).lengthSync();
      if (length > 0) {
        fingerprint = LocalFileFingerprint.capture(
          producedPath,
          expectedLength: length,
        );
      }
    } catch (_) {
      fingerprint = null;
    }
    if (fingerprint == null) return;
    try {
      _exportProvenance.recordDerivative(
        path: producedPath,
        origin: basis?.origin ?? ExportOrigin.legacy,
        identity: identity,
        sourceVersion: sourceVersion,
        sourceBytes: sourceBytes,
        // The basis is the source record captured before the conversion
        // awaited. Its owner key may have moved on since (the same raw device
        // id can reveal its MAC while the conversion runs), so the owner is
        // resolved at the write turn: a derivative recorded under a key the
        // migration has already left behind would read as another recorder's
        // copy.
        deviceId: _ownershipIdForRawId(basis?.deviceId),
        bytes: fingerprint.length,
        modifiedUs: fingerprint.modifiedUs,
        changedUs: fingerprint.changedUs,
        sampleDigest: fingerprint.sampleDigest,
      );
    } on ArgumentError {
      // Never write an invalid record.
    }
  }

  /// Drops derivatives whose source version is no longer current after the
  /// `.opus` of [fileId] advanced.
  ///
  /// Demote-only: re-ranking the catalogue moves a stale same-take `<id>.wav`
  /// out of the preferred slot at once while leaving its bytes on disk. Moving
  /// it here would discard the `_wavArtifactEpochs` proof that lets the next
  /// conversion overwrite it in place; that conversion refreshes its record.
  void _onSourceVersionAdvanced(int fileId) {
    _replaceExportedPaths(exportedPaths.toList());
  }

  /// Advances the source version of a resumed live take on its first appended
  /// frame.
  ///
  /// The record was checkpointed at the pause edge, so the first active state
  /// whose received count exceeds its source bytes proves the `.opus` grew.
  /// One bump per active episode: continuous growth afterwards keeps the
  /// version until the take pauses again. Fresh opens never bump.
  void _advanceResumedLiveSourceVersion(RealtimeStreamState s) {
    final path = s.path;
    if (!s.active) {
      if (path != null) {
        _resumedSourceBumpedPaths.remove(path);
      } else {
        _resumedSourceBumpedPaths.clear();
      }
      return;
    }
    if (!s.resumedSession) {
      if (path != null) _resumedSourceBumpedPaths.remove(path);
      return;
    }
    final id = s.fileId;
    if (path == null || id == null || id < 0) return;
    final record = _exportProvenance.recordFor(path);
    if (record == null ||
        record.origin != ExportOrigin.live ||
        record.liveToken != s.takeToken ||
        _liveRecordEpochs[path] != _realtime.freshOpenEpochForFile(id)) {
      return;
    }
    if (s.bytesReceived <= record.sourceBytes) return;
    if (!_resumedSourceBumpedPaths.add(path)) return;
    final fingerprint = LocalFileFingerprint.capture(
      path,
      expectedLength: s.bytesReceived,
    );
    // A lagging disk leaves the record uncheckpointed (0/0, empty digest),
    // which the live-append ownership branch accepts until the next checkpoint.
    _exportProvenance.advanceSourceVersion(
      path: path,
      sourceBytes: s.bytesReceived,
      modifiedUs: fingerprint?.modifiedUs,
      changedUs: fingerprint?.changedUs,
      sampleDigest: fingerprint?.sampleDigest,
    );
    _onSourceVersionAdvanced(id);
  }

  /// Serialises a conversion behind one that ran for different bytes.
  ///
  /// A matching epoch, token, identity, source version and source byte count
  /// is the same take continuing on the same source version (pause/resume):
  /// its conversion is shared, not restarted. Anything else — including a
  /// different source version or length of the same take — waits for the
  /// previous conversion to settle, so its post-check, quarantine and
  /// registration have all finished and this one cannot read, delete or rename
  /// over a path that writer still owns.
  Future<void> _settleStaleConversion(
    String path,
    int startEpoch,
    int? takeToken,
    int identity,
    int sourceVersion,
    int sourceBytes,
  ) async {
    final running = _wavConversions[path];
    if (running == null) return;
    if (running.epoch == startEpoch &&
        running.token == takeToken &&
        running.identity == identity &&
        running.sourceVersion == sourceVersion &&
        running.sourceBytes == sourceBytes) {
      return;
    }
    await running.settled.future;
  }

  /// Whether [path] can back a "已下载"/complete entry.
  ///
  /// Deliberately only `exists && length > 0`: a conversion failure still
  /// returns a usable raw `.opus` (registered and playable via the Opus muxer),
  /// so it must not be treated as "not downloaded". Only a file that vanished
  /// (deleted while a pull was still writing) is unusable.
  Future<bool> _isUsableLocalExport(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      return await file.length() > 0;
    } catch (_) {
      return false;
    }
  }

  bool _hasExactLocalCopy(int fileId, {required bool fresh}) {
    for (final file in files) {
      if (file.fileId != fileId) continue;
      return _hasExactLocalCopyEntry(file, fresh: fresh);
    }
    return false;
  }

  /// [hasLocalExportCopy] for an entry the caller already has.
  ///
  /// Kept separate so the display getters can scan the inventory once instead
  /// of looking every id up again. A fresh check reads the file directly; the
  /// display path goes through the bounded read entry instead.
  bool _hasExactLocalCopyEntry(OfflineFileEntry file, {bool fresh = false}) {
    if (!fresh) return _readLocalCopyExact(file);
    for (final path in _localCopyCandidates(file.fileId)) {
      final facts = _localFileFactsFor(path);
      if (facts == null) continue;
      if (_factsMatchLocalFile(facts, file, p.basename(path)) &&
          _exportOwnedByCurrentDevice(path, facts)) {
        return true;
      }
    }
    return false;
  }

  /// Candidate paths for a local copy of [fileId], in probe order.
  ///
  /// The catalogue exposes one path per id, so the canonical `<id>.opus` beside
  /// it is added too; every candidate is bound to [fileId] by its name. An id
  /// the inventory no longer lists has no manifest to judge against, so it has
  /// no candidates (conservative).
  List<String> _localCopyCandidates(int fileId) {
    final catalogPath = localPathsByFileId[fileId];
    if (catalogPath == null) return const <String>[];
    if (_isCanonicalLocalCopyPath(catalogPath, fileId)) {
      return <String>[catalogPath];
    }
    final paths = <String>[];
    void add(String? path) {
      if (path == null || path.isEmpty) return;
      if (ExportCatalog.fileIdFromPath(path) != fileId) return;
      if (paths.contains(path)) return;
      paths.add(path);
    }

    add(catalogPath);
    add(p.join(p.dirname(catalogPath), '$fileId.opus'));
    return paths;
  }

  int? _fileIdFromPath(String path) => ExportCatalog.fileIdFromPath(path);
}
