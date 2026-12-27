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
  }

  void _invalidateAllLocalFacts() {
    _localDirSnapshots.clear();
    _localFileFacts.clear();
    _localFactsRecheckedCandidates.clear();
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
    for (final path in oldPaths) {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        _exportProvenance.forget(path);
      }
    }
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
    } catch (error) {
      debugPrint('[Exports] stale export quarantine failed: $error');
    }
  }

  /// Disk facts for one local export path.
  ///
  /// Only facts are cached — never a completeness verdict. Every answer is
  /// recomputed from these facts plus the *current* device manifest, so a list
  /// refresh cannot be hidden by a stale boolean.
  ///
  /// [mtimeMs] is part of the cache key: an append (the realtime mirror writes
  /// one 160 B frame at a time), a truncation, a rewrite or a `.part` rename
  /// changes it and forces a re-stat. [wavDurationMs] is the only fact whose
  /// content is not fully described by length+mtime, so it expires after
  /// [_localWavHeaderTtl]; delete-confirmation paths additionally re-read it
  /// through [hasLocalExportCopyFresh].
  _LocalFileFacts? _localFileFactsFor(String path, {bool fresh = false}) {
    _localFileFactsProbeCount++;
    final normalized = p.normalize(p.absolute(path));
    final base = p.basename(normalized);
    if (fresh) {
      _localFileStatCount++;
      try {
        final stat = File(path).statSync();
        if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
          _localFileFacts.remove(path);
          return null;
        }
        final facts = _buildLocalFileFacts(
          path,
          stat.size,
          stat.modified.microsecondsSinceEpoch,
        );
        _localFileFacts[path] = facts;
        return facts;
      } catch (_) {
        _localFileFacts.remove(path);
        return null;
      }
    }
    final dir = p.dirname(normalized);
    final snapshot = _ensureLocalDirSnapshot(dir);
    final entry = snapshot.entries[base];
    if (entry == null || !entry.isFile || entry.length <= 0) {
      _localFileFacts.remove(path);
      return null;
    }
    final cached = _localFileFacts[path];
    if (cached != null &&
        cached.length == entry.length &&
        cached.mtimeUs == entry.mtimeUs) {
      if (base.endsWith('.wav')) {
        if (_now().difference(cached.wavHeaderReadAt) <
            RecorderController._localWavHeaderTtl) {
          return cached;
        }
      } else {
        return cached;
      }
    }
    final facts = _buildLocalFileFacts(path, entry.length, entry.mtimeUs);
    _localFileFacts[path] = facts;
    return facts;
  }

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

  _LocalDirSnapshot _ensureLocalDirSnapshot(String normalizedDir) {
    final generation = _localFactsReadGeneration;
    final existing = _localDirSnapshots[normalizedDir];
    if (existing != null &&
        existing.lastDirStatGeneration == generation) {
      return existing;
    }
    var modifiedUs = -1;
    var changedUs = -1;
    var isDirectory = false;
    try {
      _localDirStatCount++;
      final stat = Directory(normalizedDir).statSync();
      if (stat.type == FileSystemEntityType.directory) {
        isDirectory = true;
        modifiedUs = stat.modified.microsecondsSinceEpoch;
        changedUs = stat.changed.microsecondsSinceEpoch;
      }
    } catch (_) {
      // Missing or unreadable directory: an empty snapshot fails closed
      // without falling back to one stat per candidate path.
    }
    if (!isDirectory) {
      final missing = _LocalDirSnapshot(
        modifiedUs: -1,
        changedUs: -1,
        entries: const {},
        lastDirStatGeneration: generation,
      );
      _localDirSnapshots[normalizedDir] = missing;
      return missing;
    }
    if (existing != null &&
        existing.modifiedUs == modifiedUs &&
        existing.changedUs == changedUs) {
      final reused = _LocalDirSnapshot(
        modifiedUs: modifiedUs,
        changedUs: changedUs,
        entries: existing.entries,
        lastDirStatGeneration: generation,
      );
      _localDirSnapshots[normalizedDir] = reused;
      return reused;
    }
    final entries = <String, _LocalDirEntry>{};
    try {
      for (final child in Directory(
        normalizedDir,
      ).listSync(followLinks: false)) {
        final base = p.basename(child.path);
        try {
          _localFileStatCount++;
          final stat = child.statSync();
          entries[base] = _LocalDirEntry(
            isFile: stat.type == FileSystemEntityType.file,
            length: stat.size,
            mtimeUs: stat.modified.microsecondsSinceEpoch,
          );
        } catch (_) {
          // A broken link or unreadable entry is not a valid local copy.
        }
      }
    } catch (_) {}
    final snapshot = _LocalDirSnapshot(
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      entries: entries,
      lastDirStatGeneration: generation,
    );
    _localDirSnapshots[normalizedDir] = snapshot;
    return snapshot;
  }

  _LocalFileFacts? _verifyLocalFileFactsNow(String path) {
    final normalized = p.normalize(p.absolute(path));
    final dir = p.dirname(normalized);
    final base = p.basename(normalized);
    _localFileStatCount++;
    try {
      final stat = File(path).statSync();
      final mtimeUs = stat.modified.microsecondsSinceEpoch;
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
        _localFileFacts.remove(path);
        _updateLocalDirEntry(
          dir,
          base,
          _LocalDirEntry(
            isFile: stat.type == FileSystemEntityType.file,
            length: stat.size,
            mtimeUs: mtimeUs,
          ),
        );
        return null;
      }
      final facts = _buildLocalFileFacts(path, stat.size, mtimeUs);
      _localFileFacts[path] = facts;
      _updateLocalDirEntry(
        dir,
        base,
        _LocalDirEntry(isFile: true, length: stat.size, mtimeUs: mtimeUs),
      );
      return facts;
    } catch (_) {
      _localFileFacts.remove(path);
      _updateLocalDirEntry(dir, base, null);
      return null;
    }
  }

  void _updateLocalDirEntry(
    String normalizedDir,
    String base,
    _LocalDirEntry? entry,
  ) {
    final snapshot = _localDirSnapshots[normalizedDir];
    if (snapshot == null) return;
    final entries = Map<String, _LocalDirEntry>.of(snapshot.entries);
    if (entry == null) {
      entries.remove(base);
    } else {
      entries[base] = entry;
    }
    _localDirSnapshots[normalizedDir] = _LocalDirSnapshot(
      modifiedUs: snapshot.modifiedUs,
      changedUs: snapshot.changedUs,
      entries: entries,
      lastDirStatGeneration: snapshot.lastDirStatGeneration,
    );
  }

  void _installLocalDirectorySnapshot(
    String dirPath,
    Iterable<String> paths,
  ) {
    final normalizedDir = p.normalize(p.absolute(dirPath));
    var modifiedUs = -1;
    var changedUs = -1;
    try {
      _localDirStatCount++;
      final stat = Directory(normalizedDir).statSync();
      if (stat.type == FileSystemEntityType.directory) {
        modifiedUs = stat.modified.microsecondsSinceEpoch;
        changedUs = stat.changed.microsecondsSinceEpoch;
      }
    } catch (_) {}
    final entries = <String, _LocalDirEntry>{};
    for (final path in paths) {
      final normalized = p.normalize(p.absolute(path));
      if (!p.equals(p.dirname(normalized), normalizedDir)) continue;
      try {
        _localFileStatCount++;
        final stat = File(path).statSync();
        entries[p.basename(normalized)] = _LocalDirEntry(
          isFile: stat.type == FileSystemEntityType.file,
          length: stat.size,
          mtimeUs: stat.modified.microsecondsSinceEpoch,
        );
      } catch (_) {}
    }
    _localDirSnapshots[normalizedDir] = _LocalDirSnapshot(
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      entries: entries,
      lastDirStatGeneration: _localFactsReadGeneration,
    );
  }

  void _installMissingLocalDirectorySnapshot(String dirPath) {
    final normalizedDir = p.normalize(p.absolute(dirPath));
    _localDirSnapshots[normalizedDir] = _LocalDirSnapshot(
      modifiedUs: -1,
      changedUs: -1,
      entries: const {},
      lastDirStatGeneration: _localFactsReadGeneration,
    );
  }

  int? _readWavDurationMsSync(String path, int length) {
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
    final facts = _localFileFactsFor(path, fresh: true);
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
        claim.deviceId == _currentDeviceId &&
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

  /// Whether [path] is a byte- or duration-exact local copy of [file].
  ///
  /// `.opus.bin` is deliberately not accepted: it is only the Wi-Fi raw
  /// fallback for an undecrypted stream, not a playable local recording. A
  /// length-equal ciphertext must trigger a real re-download, never count as
  /// "already exported".
  Future<bool> _isCompleteLocalExportFile(
    OfflineFileEntry file,
    String path,
  ) async {
    final name = p.basename(path);
    if (file.payloadBytes <= 0) return false;
    if (name.endsWith('.opus.bin')) return false;
    final facts = _localFileFactsFor(path, fresh: true);
    if (facts == null) return false;
    if (!_matchesExactLocalCopy(
      name: name,
      length: facts.length,
      wavDurationMs: facts.wavDurationMs,
      file: file,
    )) {
      return false;
    }
    // Exact bytes are necessary but not sufficient: the current recorder must
    // own them (a copy of another device, or an unowned legacy file while two
    // devices are known, is not this device's saved copy).
    return _exportOwnedByCurrentDevice(path, facts);
  }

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
    try {
      // Ownership, pruning and legacy adoption are only meaningful once the
      // index and the persisted device have settled; a scan started earlier
      // waits instead of guessing which recorder owns the library.
      await _exportProvenanceLoaded;
      await _persistedDeviceLoaded;
      final dir = await _localExportDirectory();
      if (!await dir.exists()) {
        // Nothing under the export directory can still exist; keeping the old
        // registry would make the delete dialog promise a local copy that is
        // gone (and disable the re-download button for a missing file).
        if (_wavCleanupRunning) {
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
        _exportProvenance.pruneMissing(const {});
        _replaceExportedPaths(const []);
        _installMissingLocalDirectorySnapshot(dir.path);
        _wavCleanupLabels.clear();
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      final paths = <String>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (ExportCatalog.isSupportedExportPath(name)) {
          paths.add(entity.path);
        }
      }
      final scanHook = localExportScanHook;
      if (scanHook != null) await scanHook();
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      // A scan is the catalog's source of truth, not a union: a recording
      // deleted outside the app must stop showing as "已下载". Entries the scan
      // did not see are kept only while their file still exists (a live stream
      // or a WAV conversion may have registered one while the directory was
      // being read).
      final scanned = paths.toSet();
      final kept = <String>[];
      for (final path in exportedPaths) {
        if (scanned.contains(path)) continue;
        try {
          if (await File(path).exists()) kept.add(path);
        } catch (_) {}
      }
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      final catalogPaths = [...kept, ...paths];
      // Keep provenance for every path that is still part of the catalogue
      // (scanned or kept), including paths registered while the listing ran.
      _exportProvenance.pruneMissing(catalogPaths.toSet());
      await _adoptLegacyCatalogPaths(catalogPaths);
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      _replaceExportedPaths(catalogPaths);
      _installLocalDirectorySnapshot(dir.path, catalogPaths);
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

  /// Proves [dirPath] is a directory the delete batch can unlink from.
  ///
  /// `Directory.list` needs read permission only: a directory with mode
  /// `0600`, `0400` or `0640` still yields its entry names, while nothing
  /// inside can be stat'ed, opened or unlinked, and `File.delete()` reports
  /// `PathNotFoundException` for a file that is still there. Draining the
  /// listing therefore exercises search access and keeps the two exceptions
  /// the caller distinguishes unchanged: a missing directory still throws
  /// [PathNotFoundException] (stale row), mode `0300` (write+search, no
  /// readdir) throws [PathAccessException] (access refusal).
  ///
  /// The stat then requires a real directory with at least one write bit
  /// (`0x92`) and one search/execute bit (`0x49`); `0600`/`0400`/`0640` (no
  /// search) and `0500` (no write) fail here with a [FileSystemException]
  /// before any unlink. Deliberately no probe entry is created, so a directory
  /// whose ACL allows `add_subdirectory` but denies `delete_child` cannot
  /// leave a `.delete-probe*` behind.
  Future<void> _assertExportDirectoryDeletable(String dirPath) async {
    // Missing -> PathNotFoundException; mode 0300 -> PathAccessException.
    await Directory(dirPath).list(followLinks: false).drain<void>();
    final stat = await FileStat.stat(dirPath);
    final mode = stat.mode;
    final anyWrite = (mode & 0x92) != 0;
    final anyExec = (mode & 0x49) != 0;
    if (stat.type != FileSystemEntityType.directory || !anyWrite || !anyExec) {
      throw FileSystemException(
        'local export directory is not writable/searchable '
        '(mode=0o${mode.toRadixString(8)})',
        dirPath,
      );
    }
  }

  /// All first-level App-written names belonging to [path]/[id] that are the
  /// same recording as the selected path.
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
  /// A directory that cannot be listed throws instead of returning a partial
  /// set: `deleteLocalExports` must refuse the whole batch before it revokes a
  /// claim or deletes anything. It never widens the delete set beyond
  /// [LocalExportDerivatives].
  Future<({Set<String> candidates, Set<String> sameIdSupported})>
  _logicalPathsForExplicitDelete(String path, int? id) async {
    final dirPath = p.dirname(path);
    final candidates = <String>{path};
    if (id == null) {
      // `isSupportedExportPath` accepts any run of digits, but an oversized
      // run makes `fileIdFromPath` return null. There is no id whose
      // derivatives could be matched, so the listing is a readability probe
      // only: an unreadable/missing directory still refuses the whole batch,
      // while a readable one deletes just the selected path.
      await Directory(dirPath).list(followLinks: false).drain<void>();
      return (candidates: candidates, sameIdSupported: const <String>{});
    }
    final selectedStem = _exportStemForName(p.basename(path), id);
    final selectedIdentity = _exportIdentityOfPath(path);
    bool belongsToSelection(String candidate) {
      if (candidate == path) return true;
      final stem = _exportStemForName(p.basename(candidate), id);
      if (stem == null || stem == selectedStem) return true;
      return selectedIdentity == _exportStemIdentity(dirPath, stem);
    }

    final sameIdSupported = <String>{};
    await for (final entity in Directory(dirPath).list(followLinks: false)) {
      if (entity is! File) continue;
      final entityPath = entity.path;
      if (ExportCatalog.isSupportedExportPath(entityPath) &&
          ExportCatalog.fileIdFromPath(entityPath) == id) {
        sameIdSupported.add(entityPath);
      }
      if (!LocalExportDerivatives.isOwnedName(p.basename(entityPath), id)) {
        continue;
      }
      if (belongsToSelection(entityPath)) candidates.add(entityPath);
    }
    for (final name in LocalExportDerivatives.explicitDeleteNames(
      p.basename(path),
      id,
    )) {
      final candidate = p.join(dirPath, name);
      if (belongsToSelection(candidate)) candidates.add(candidate);
    }
    return (candidates: candidates, sameIdSupported: sameIdSupported);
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
      if (!File(ogg).existsSync()) _exportProvenance.forget(ogg);
      final oggTmp = p.join(dirPath, '$stem.ogg.tmp');
      await _deleteQuietly(File(oggTmp));
      if (!File(oggTmp).existsSync()) _exportProvenance.forget(oggTmp);
    }
    try {
      await for (final entity in Directory(dirPath).list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (stems.any(
          (stem) => LocalExportDerivatives.isSidecarForStem(name, stem),
        )) {
          await _deleteQuietly(entity);
          if (!File(entity.path).existsSync()) {
            _exportProvenance.forget(entity.path);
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
  void _replaceExportedPaths(Iterable<String> paths) {
    exportedPaths = [];
    localPathsByFileId.clear();
    _registeredLivePath = null;
    _registerExportedPaths(paths);
    _debugAssertLocalPathIndex();
  }

  /// Registers newly exported paths; called when a new export path is first
  /// seen (rename/delete paths go through [_replaceExportedPaths]).
  ///
  /// Callers that remove paths must use [_replaceExportedPaths] instead.
  ///
  /// When a fresh path arrives, [exportedPaths] and [localPathsByFileId] are
  /// fully rebuilt together so the map is always the `{fileId: path}`
  /// projection of the catalog. Do not update either side alone.
  void _registerExportedPaths(Iterable<String> paths) {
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
    _localFileFacts.removeWhere(
      (path, _) =>
          !live.contains(path) && !_preservedExportPaths.contains(path),
    );
    _invalidateAllLocalFacts();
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
        deviceId: basis?.deviceId,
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
  /// Kept separate so [unexportedFiles] can scan the inventory once instead of
  /// looking every id up again.
  bool _hasExactLocalCopyEntry(OfflineFileEntry file, {bool fresh = false}) {
    for (final path in _localCopyCandidates(file.fileId)) {
      var facts = _localFileFactsFor(path, fresh: fresh);
      if (facts == null) continue;
      bool matches(_LocalFileFacts candidate) => _matchesExactLocalCopy(
        name: p.basename(path),
        length: candidate.length,
        wavDurationMs: candidate.wavDurationMs,
        file: file,
      );
      if (matches(facts) && _exportOwnedByCurrentDevice(path, facts)) {
        return true;
      }
      if (fresh) continue;
      final normalized = p.normalize(p.absolute(path));
      if (!_localFactsRecheckedCandidates.add(normalized)) continue;
      facts = _verifyLocalFileFactsNow(path);
      if (facts != null &&
          matches(facts) &&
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
    final paths = <String>[];
    void add(String? path) {
      if (path == null || path.isEmpty) return;
      if (ExportCatalog.fileIdFromPath(path) != fileId) return;
      if (paths.contains(path)) return;
      paths.add(path);
    }

    final catalogPath = localPathsByFileId[fileId];
    add(catalogPath);
    if (catalogPath != null) {
      add(p.join(p.dirname(catalogPath), '$fileId.opus'));
    }
    return paths;
  }

  int? _fileIdFromPath(String path) => ExportCatalog.fileIdFromPath(path);
}
