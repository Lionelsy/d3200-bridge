part of '../recorder_controller.dart';

/// How one local export directory scan ended.
enum _LocalScanOutcome {
  /// Both directory stats agreed; the listing and facts are publishable.
  listed,

  /// The directory is absent or not a directory.
  missing,

  /// The directory stamp changed between the two stats.
  changed,

  /// The second directory stat failed or stopped being a directory.
  secondStatError,

  /// The listing or the first directory stat threw.
  listError,

  /// The scan was superseded or the controller was disposed.
  aborted,
}

class _DirStamp {
  const _DirStamp(this.modifiedUs, this.changedUs);

  final int modifiedUs;
  final int changedUs;

  bool sameAs(_DirStamp? other) =>
      other != null &&
      other.modifiedUs == modifiedUs &&
      other.changedUs == changedUs;
}

class _LocalDirScanResult {
  const _LocalDirScanResult({
    required this.outcome,
    required this.dir,
    this.entries = const {},
    this.entryPaths = const [],
    this.firstStamp,
    this.secondStamp,
  });

  final _LocalScanOutcome outcome;

  /// Normalized directory path.
  final String dir;

  /// Regular-file children with a positive length, keyed by base name.
  final Map<String, _LocalDirEntry> entries;

  /// Raw paths of every listed regular file whose name is a supported export.
  final List<String> entryPaths;

  final _DirStamp? firstStamp;
  final _DirStamp? secondStamp;
}

class _LocalScanFacts {
  const _LocalScanFacts(this.factsByPath);

  /// Facts per normalized path key for this directory's listed supported paths
  /// and known-but-absent paths; a null value means "not present".
  final Map<String, _LocalFileFacts?> factsByPath;
}

class _LocalPublishResult {
  const _LocalPublishResult({
    required this.published,
    required this.entriesFull,
    required this.skippedNewer,
    required this.trailing,
  });

  const _LocalPublishResult.notPublished()
    : published = false,
      entriesFull = false,
      skippedNewer = false,
      trailing = false;

  final bool published;
  final bool entriesFull;
  final bool skippedNewer;
  final bool trailing;
}

/// Local-file facts index: async scanning, reconciliation, publishing and the
/// precise-update hooks that keep the index in step with internal writes.
extension _RecorderControllerLocalFactsScan on RecorderController {
  /// Bumps the precise sequence and records it for the given path/directory.
  ///
  /// Outside any active scan the maps are cleared first, so they never grow
  /// past the hook's own entry between scans.
  int _bumpLocalFactsPreciseSeq({String? key, String? dir}) {
    final seq = ++_localFactsPreciseSeq;
    if (_localFactsActiveScanStarts.isEmpty) {
      _localFactsPreciseSeqByPath.clear();
      _localFactsDirPreciseSeq.clear();
    }
    if (key != null) _localFactsPreciseSeqByPath[key] = seq;
    if (dir != null) _localFactsDirPreciseSeq[dir] = seq;
    return seq;
  }

  /// Removes one finished scan start and prunes sequence entries no in-flight
  /// scan can still need.
  void _unregisterLocalFactsScanStart(int startSeq) {
    _localFactsActiveScanStarts.remove(startSeq);
    if (_localFactsActiveScanStarts.isEmpty) {
      _localFactsPreciseSeqByPath.clear();
      _localFactsDirPreciseSeq.clear();
      return;
    }
    var min = _localFactsActiveScanStarts.first;
    for (final value in _localFactsActiveScanStarts) {
      if (value < min) min = value;
    }
    _localFactsPreciseSeqByPath.removeWhere((_, seq) => seq <= min);
    _localFactsDirPreciseSeq.removeWhere((_, seq) => seq <= min);
  }

  /// Event-path directory stamp used by precise hooks (not counted).
  _DirStamp? _eventLocalDirStamp(String normalizedDir) {
    try {
      final stat = Directory(normalizedDir).statSync();
      if (stat.type != FileSystemEntityType.directory) return null;
      return _DirStamp(
        stat.modified.microsecondsSinceEpoch,
        stat.changed.microsecondsSinceEpoch,
      );
    } catch (_) {
      return null;
    }
  }

  /// Precise update for a freshly written/registered file: event-path stat
  /// (uncounted), regular-file check, WAV header sync read, facts and entry
  /// write, directory stamp refresh when a snapshot exists.
  void _localFactsPreciseRecordFile(String path) {
    _localFactsPreciseUpdateCount++;
    final lookup = _localFactsPathOf(path);
    final key = lookup.key;
    final dir = lookup.dir;
    final base = lookup.base;
    _LocalFileFacts? facts;
    _LocalDirEntry? entry;
    try {
      final stat = File(key).statSync();
      if (stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          FileSystemEntity.typeSync(key, followLinks: false) ==
              FileSystemEntityType.file) {
        final mtimeUs = stat.modified.microsecondsSinceEpoch;
        facts = _buildLocalFileFacts(key, stat.size, mtimeUs);
        entry = _LocalDirEntry(
          isFile: true,
          length: stat.size,
          mtimeUs: mtimeUs,
        );
      }
    } catch (_) {
      facts = null;
      entry = null;
    }
    if (facts != null) {
      _localFileFacts[key] = facts;
    } else {
      _localFileFacts.remove(key);
    }
    _bumpLocalFactsPreciseSeq(key: key, dir: dir);
    final snapshot = _localDirSnapshots[dir];
    if (snapshot == null) return;
    if (entry != null) {
      snapshot.entries[base] = entry;
    } else {
      snapshot.entries.remove(base);
    }
    final stamp = _eventLocalDirStamp(dir);
    if (stamp == null) {
      _localDirSnapshots.remove(dir);
      return;
    }
    _localDirSnapshots[dir] = snapshot.copyWith(
      modifiedUs: stamp.modifiedUs,
      changedUs: stamp.changedUs,
    );
  }

  /// Precise removal of [path]'s facts and snapshot entry; never stats.
  void _localFactsPreciseRemove(String path) {
    _localFactsPreciseUpdateCount++;
    final lookup = _localFactsPathOf(path);
    final key = lookup.key;
    final dir = lookup.dir;
    final base = lookup.base;
    _localFileFacts.remove(key);
    _localOwnershipProofs.remove(key);
    _localFactsReadStatusByKey.remove(key);
    _localDirSnapshots[dir]?.entries.remove(base);
    _bumpLocalFactsPreciseSeq(key: key, dir: dir);
  }

  /// Precise move of facts and entries from [from] to [to]; no file or
  /// directory stat.
  void _localFactsPreciseMove(String from, String to) {
    _localFactsPreciseUpdateCount++;
    final fromLookup = _localFactsPathOf(from);
    final toLookup = _localFactsPathOf(to);
    final facts = _localFileFacts.remove(fromLookup.key);
    _localFactsReadStatusByKey.remove(fromLookup.key);
    if (facts != null) _localFileFacts[toLookup.key] = facts;
    _localDirSnapshots[fromLookup.dir]?.entries.remove(fromLookup.base);
    final toSnapshot = _localDirSnapshots[toLookup.dir];
    if (toSnapshot != null && facts != null) {
      toSnapshot.entries[toLookup.base] = _LocalDirEntry(
        isFile: true,
        length: facts.length,
        mtimeUs: facts.mtimeUs,
      );
    }
    _bumpLocalFactsPreciseSeq(key: fromLookup.key, dir: fromLookup.dir);
    _bumpLocalFactsPreciseSeq(key: toLookup.key, dir: toLookup.dir);
  }

  /// Precise adoption of already-known [facts] for [path]; no file stat.
  void _localFactsPreciseAdopt(
    String path,
    _LocalFileFacts facts, {
    bool refreshDirStamp = true,
  }) {
    _localFactsPreciseUpdateCount++;
    final lookup = _localFactsPathOf(path);
    final key = lookup.key;
    final dir = lookup.dir;
    final base = lookup.base;
    _localFileFacts[key] = facts;
    _bumpLocalFactsPreciseSeq(key: key, dir: dir);
    final snapshot = _localDirSnapshots[dir];
    if (snapshot == null) return;
    snapshot.entries[base] = _LocalDirEntry(
      isFile: true,
      length: facts.length,
      mtimeUs: facts.mtimeUs,
    );
    if (!refreshDirStamp) return;
    final stamp = _eventLocalDirStamp(dir);
    if (stamp == null) {
      _localDirSnapshots.remove(dir);
      return;
    }
    _localDirSnapshots[dir] = snapshot.copyWith(
      modifiedUs: stamp.modifiedUs,
      changedUs: stamp.changedUs,
    );
  }

  /// Refreshes the directory stamps of [dirs] in one batch (one uncounted
  /// event-path stat per dir); recovers a missing/error snapshot as a
  /// stamp-only listing and drops a snapshot whose directory is gone.
  void _localFactsPreciseRefreshDirs(Iterable<String> dirs) {
    _localFactsPreciseUpdateCount++;
    final normalized = <String>{
      for (final dir in dirs) p.normalize(p.absolute(dir)),
    };
    for (final dir in normalized) {
      final stamp = _eventLocalDirStamp(dir);
      _bumpLocalFactsPreciseSeq(dir: dir);
      final snapshot = _localDirSnapshots[dir];
      if (snapshot == null) continue;
      if (stamp == null) {
        _localDirSnapshots.remove(dir);
        continue;
      }
      final recovered = snapshot.status == _LocalDirStatus.listed
          ? snapshot
          : snapshot.copyWith(
              status: _LocalDirStatus.listed,
              entriesFull: false,
            );
      _localDirSnapshots[dir] = recovered.copyWith(
        modifiedUs: stamp.modifiedUs,
        changedUs: stamp.changedUs,
      );
    }
  }

  /// Shared async scan of one export directory. Never throws.
  Future<_LocalDirScanResult> _scanLocalExportDirectory(
    String normalizedDir, {
    required bool Function() abort,
  }) async {
    _LocalDirScanResult aborted() =>
        _LocalDirScanResult(outcome: _LocalScanOutcome.aborted, dir: normalizedDir);
    if (abort()) return aborted();
    _DirStamp first;
    try {
      final stat = await Directory(normalizedDir).stat();
      if (abort()) return aborted();
      if (stat.type != FileSystemEntityType.directory) {
        return _LocalDirScanResult(
          outcome: _LocalScanOutcome.missing,
          dir: normalizedDir,
        );
      }
      first = _DirStamp(
        stat.modified.microsecondsSinceEpoch,
        stat.changed.microsecondsSinceEpoch,
      );
    } catch (_) {
      if (abort()) return aborted();
      return _LocalDirScanResult(
        outcome: _LocalScanOutcome.listError,
        dir: normalizedDir,
      );
    }
    final entries = <String, _LocalDirEntry>{};
    final entryPaths = <String>[];
    final pending = <File>[];
    const yieldEvery = RecorderController._localFactsScanYieldEntries;

    /// Stats the pending files concurrently (one event-loop round trip per
    /// chunk instead of one per entry), records the regular non-empty ones
    /// and, for a full chunk, yields the event loop once. Returns false when
    /// the scan was aborted.
    Future<bool> flushPending({required bool yieldAfter}) async {
      if (pending.isEmpty) return !abort();
      final chunk = List<File>.of(pending);
      pending.clear();
      final stats = await Future.wait(chunk.map((file) => file.stat()));
      for (var i = 0; i < chunk.length; i++) {
        final stat = stats[i];
        if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
          continue;
        }
        entries[p.basename(chunk[i].path)] = _LocalDirEntry(
          isFile: true,
          length: stat.size,
          mtimeUs: stat.modified.microsecondsSinceEpoch,
        );
      }
      if (yieldAfter) await Future<void>.delayed(Duration.zero);
      return !abort();
    }

    try {
      _exportDirectoryListCount++;
      await for (final entity in Directory(
        normalizedDir,
      ).list(followLinks: false)) {
        if (entity is! File) continue;
        final base = p.basename(entity.path);
        if (ExportCatalog.isSupportedExportName(base)) {
          entryPaths.add(entity.path);
        }
        pending.add(entity);
        if (pending.length >= yieldEvery) {
          if (!await flushPending(yieldAfter: true)) return aborted();
        }
      }
    } catch (_) {
      if (abort()) return aborted();
      return _LocalDirScanResult(
        outcome: _LocalScanOutcome.listError,
        dir: normalizedDir,
      );
    }
    if (pending.isNotEmpty) {
      if (!await flushPending(yieldAfter: false)) return aborted();
    }
    if (abort()) return aborted();
    final secondStatError = _LocalDirScanResult(
      outcome: _LocalScanOutcome.secondStatError,
      dir: normalizedDir,
      entries: entries,
      entryPaths: entryPaths,
      firstStamp: first,
      secondStamp: first,
    );
    _DirStamp second;
    try {
      final stat = await Directory(normalizedDir).stat();
      if (abort()) return aborted();
      if (stat.type != FileSystemEntityType.directory) {
        return secondStatError;
      }
      second = _DirStamp(
        stat.modified.microsecondsSinceEpoch,
        stat.changed.microsecondsSinceEpoch,
      );
    } catch (_) {
      if (abort()) return aborted();
      return secondStatError;
    }
    if (!second.sameAs(first)) {
      return _LocalDirScanResult(
        outcome: _LocalScanOutcome.changed,
        dir: normalizedDir,
        entries: entries,
        entryPaths: entryPaths,
        firstStamp: first,
        secondStamp: second,
      );
    }
    return _LocalDirScanResult(
      outcome: _LocalScanOutcome.listed,
      dir: normalizedDir,
      entries: entries,
      entryPaths: entryPaths,
      firstStamp: first,
      secondStamp: second,
    );
  }

  /// Async WAV-header duration read (no sync-read counter; the reconcile and
  /// the async scan are the only callers).
  Future<int?> _readWavDurationMsAsync(String path, int length) async {
    RandomAccessFile? input;
    try {
      input = await File(path).open();
      final header = Uint8List.fromList(
        await input.read(length < 44 ? length : 44),
      );
      return AudioDuration.wavDurationFromHeader(
        header,
        length,
      )?.inMilliseconds;
    } catch (_) {
      return null;
    } finally {
      try {
        await input?.close();
      } catch (_) {}
    }
  }

  /// Cached facts for a listed entry when length, mtime and (for `.wav`) the
  /// header age still match; null when the facts must be rebuilt.
  _LocalFileFacts? _reusableScanFacts(
    String key,
    String base,
    _LocalDirEntry entry,
  ) {
    final cached = _localFileFacts[key];
    if (cached == null ||
        cached.length != entry.length ||
        cached.mtimeUs != entry.mtimeUs) {
      return null;
    }
    if (base.endsWith('.wav') &&
        _now().difference(cached.wavHeaderReadAt) >=
            RecorderController._localWavHeaderTtl) {
      return null;
    }
    return cached;
  }

  /// Builds facts for every listed supported export path of the scan plus
  /// every known path in the same directory (null means "not present").
  ///
  /// `.wav` headers are read asynchronously in small concurrent batches (one
  /// event-loop round trip per batch, not one per WAV), and both passes yield
  /// the event loop every [_localFactsScanYieldEntries] processed keys.
  Future<_LocalScanFacts> _buildScanFacts(_LocalDirScanResult scan) async {
    final dir = scan.dir;
    final byPath = <String, _LocalFileFacts?>{};
    for (final path in scan.entryPaths) {
      final lookup = _localFactsPathOf(path);
      if (lookup.dir != dir) continue;
      byPath.putIfAbsent(lookup.key, () => null);
    }
    void addKnown(Iterable<String> paths) {
      for (final path in paths) {
        final lookup = _localFactsPathOf(path);
        if (lookup.dir != dir) continue;
        byPath.putIfAbsent(lookup.key, () => null);
      }
    }

    addKnown(_localFileFacts.keys);
    addKnown(exportedPaths);
    addKnown(localPathsByFileId.values);
    final now = _now();
    const yieldEvery = RecorderController._localFactsScanYieldEntries;
    const wavReadChunk = 64;
    final wavPending = <({String key, _LocalDirEntry entry})>[];
    var processed = 0;
    for (final key in byPath.keys.toList()) {
      final base = p.basename(key);
      final entry = scan.entries[base];
      if (entry == null || entry.length <= 0) {
        byPath[key] = null;
      } else {
        final reusable = _reusableScanFacts(key, base, entry);
        if (reusable != null) {
          byPath[key] = reusable;
        } else if (base.endsWith('.wav')) {
          wavPending.add((key: key, entry: entry));
        } else {
          byPath[key] = _LocalFileFacts(
            length: entry.length,
            mtimeUs: entry.mtimeUs,
            mtimeMs: entry.mtimeUs ~/ 1000,
            wavDurationMs: null,
            wavHeaderReadAt: now,
          );
        }
      }
      processed++;
      if (processed % yieldEvery == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    for (var start = 0; start < wavPending.length; start += wavReadChunk) {
      final end = start + wavReadChunk < wavPending.length
          ? start + wavReadChunk
          : wavPending.length;
      final chunk = wavPending.sublist(start, end);
      final durations = await Future.wait(<Future<int?>>[
        for (final item in chunk)
          _readWavDurationMsAsync(item.key, item.entry.length),
      ]);
      for (var i = 0; i < chunk.length; i++) {
        final item = chunk[i];
        byPath[item.key] = _LocalFileFacts(
          length: item.entry.length,
          mtimeUs: item.entry.mtimeUs,
          mtimeMs: item.entry.mtimeUs ~/ 1000,
          wavDurationMs: durations[i],
          wavHeaderReadAt: now,
        );
      }
      processed += chunk.length;
      if (processed % yieldEvery == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    return _LocalScanFacts(byPath);
  }

  /// Publishes one scanned directory's snapshot and facts. Synchronous, never
  /// notifies.
  _LocalPublishResult _publishLocalFactsScan(
    _LocalDirScanResult scan,
    int startSeq,
    int scanId,
    int epoch, {
    _LocalScanFacts? scanFacts,
    bool? dirPreciseOverride,
  }) {
    final dir = scan.dir;
    if (_disposed || epoch != _localFactsReconcileEpoch) {
      return const _LocalPublishResult.notPublished();
    }
    final latest = _localFactsLatestScanId[dir] ?? scanId;
    final publishedId = _localFactsPublishedScanId[dir] ?? 0;
    if (scanId < publishedId || scanId < latest) {
      return const _LocalPublishResult(
        published: false,
        entriesFull: false,
        skippedNewer: true,
        trailing: false,
      );
    }
    final outcome = scan.outcome;
    if (outcome == _LocalScanOutcome.listError ||
        outcome == _LocalScanOutcome.secondStatError ||
        outcome == _LocalScanOutcome.aborted ||
        outcome == _LocalScanOutcome.changed) {
      return const _LocalPublishResult.notPublished();
    }
    final dirPrecise =
        dirPreciseOverride ??
        ((_localFactsDirPreciseSeq[dir] ?? 0) > startSeq);
    if (outcome == _LocalScanOutcome.missing) {
      if (dirPrecise) {
        return const _LocalPublishResult(
          published: false,
          entriesFull: false,
          skippedNewer: false,
          trailing: true,
        );
      }
      final staleKeys = <String>[
        for (final key in _localFileFacts.keys)
          if (p.dirname(key) == dir &&
              (_localFactsPreciseSeqByPath[key] ?? 0) <= startSeq)
            key,
      ];
      for (final key in staleKeys) {
        _localFileFacts.remove(key);
        _localOwnershipProofs.remove(key);
      }
      _localDirSnapshots[dir] = _LocalDirSnapshot(
        status: _LocalDirStatus.missing,
        modifiedUs: -1,
        changedUs: -1,
        entries: <String, _LocalDirEntry>{},
        lastDirStatGeneration: _localFactsReadGeneration,
        entriesFull: true,
      );
      _localFactsPublishedScanId[dir] = scanId;
      return const _LocalPublishResult(
        published: true,
        entriesFull: true,
        skippedNewer: false,
        trailing: false,
      );
    }
    final facts = scanFacts;
    if (facts == null) return const _LocalPublishResult.notPublished();
    final entries = Map<String, _LocalDirEntry>.of(scan.entries);
    final factsByKey = <String, _LocalFileFacts>{};
    for (final entry in facts.factsByPath.entries) {
      final value = entry.value;
      if (value == null || p.dirname(entry.key) != dir) continue;
      factsByKey[entry.key] = value;
    }
    final preciseKeys = <String>{
      for (final entry in _localFactsPreciseSeqByPath.entries)
        if (entry.value > startSeq && p.dirname(entry.key) == dir)
          entry.key,
    };
    final currentSnapshot = _localDirSnapshots[dir];
    for (final key in preciseKeys) {
      final base = p.basename(key);
      final currentEntry = currentSnapshot?.entries[base];
      final currentFacts = _localFileFacts[key];
      if (currentEntry != null) {
        entries[base] = currentEntry;
      } else if (currentFacts != null) {
        entries[base] = _LocalDirEntry(
          isFile: true,
          length: currentFacts.length,
          mtimeUs: currentFacts.mtimeUs,
        );
      } else {
        entries.remove(base);
      }
      if (currentFacts != null) {
        factsByKey[key] = currentFacts;
      } else {
        factsByKey.remove(key);
      }
    }
    var entriesFull = true;
    _DirStamp? stamp;
    if (dirPrecise) {
      final fresh = _eventLocalDirStamp(dir);
      if (fresh == null) {
        return const _LocalPublishResult(
          published: false,
          entriesFull: false,
          skippedNewer: false,
          trailing: true,
        );
      }
      if (!fresh.sameAs(scan.secondStamp)) entriesFull = false;
      stamp = fresh;
    } else {
      stamp = scan.firstStamp;
      if (stamp == null) return const _LocalPublishResult.notPublished();
    }
    final staleKeys = <String>[
      for (final key in _localFileFacts.keys)
        if (p.dirname(key) == dir && !factsByKey.containsKey(key)) key,
    ];
    for (final key in staleKeys) {
      _localFileFacts.remove(key);
      _localOwnershipProofs.remove(key);
    }
    for (final entry in factsByKey.entries) {
      _localFileFacts[entry.key] = entry.value;
    }
    _localDirSnapshots[dir] = _LocalDirSnapshot(
      status: _LocalDirStatus.listed,
      modifiedUs: stamp.modifiedUs,
      changedUs: stamp.changedUs,
      entries: entries,
      lastDirStatGeneration: _localFactsReadGeneration,
      entriesFull: entriesFull,
    );
    _localFactsPublishedScanId[dir] = scanId;
    return _LocalPublishResult(
      published: true,
      entriesFull: entriesFull,
      skippedNewer: false,
      trailing: !entriesFull,
    );
  }

  /// Pure-memory verdict for a published shown key (no I/O, no budget).
  LocalCopyStatus _publishMemoryVerdict(
    String key,
    Map<int, OfflineFileEntry> inventory,
  ) {
    final lookup = _localFactsPathOf(key);
    final base = lookup.base;
    final snapshot = _localDirSnapshots[lookup.dir];
    if (snapshot == null || snapshot.status == _LocalDirStatus.error) {
      return LocalCopyStatus.unknown;
    }
    _LocalDirEntry? entry;
    if (snapshot.status == _LocalDirStatus.listed) {
      entry = snapshot.entries[base];
    }
    if (entry == null) {
      if (snapshot.status == _LocalDirStatus.missing || snapshot.entriesFull) {
        return LocalCopyStatus.missing;
      }
      return LocalCopyStatus.unknown;
    }
    if (!entry.isFile || entry.length <= 0) return LocalCopyStatus.missing;
    final facts = _localFileFacts[key];
    if (facts == null ||
        facts.length != entry.length ||
        facts.mtimeUs != entry.mtimeUs) {
      return LocalCopyStatus.unknown;
    }
    final fileId = ExportCatalog.fileIdFromPath(key);
    final file = fileId == null ? null : inventory[fileId];
    if (file == null) return LocalCopyStatus.unknown;
    if (!_factsMatchLocalFile(facts, file, base)) {
      return LocalCopyStatus.missing;
    }
    switch (_ownershipInMemory(key, facts)) {
      case _LocalFactsOwnership.owned:
        return LocalCopyStatus.exact;
      case _LocalFactsOwnership.notOwned:
        return LocalCopyStatus.missing;
      case _LocalFactsOwnership.needsDisk:
        return LocalCopyStatus.unknown;
    }
  }

  /// Shown-state token for [key]: the cached facts when present, else the
  /// listed snapshot entry, else null.
  Object? _localFactsShownStateFor(String key) {
    final facts = _localFileFacts[key];
    if (facts != null) return facts;
    final lookup = _localFactsPathOf(key);
    final snapshot = _localDirSnapshots[lookup.dir];
    if (snapshot != null && snapshot.status == _LocalDirStatus.listed) {
      return snapshot.entries[lookup.base];
    }
    return null;
  }

  /// Whether two [_localFactsShownStateFor] tokens describe the same shown
  /// facts: presence, length, mtime, file-ness and WAV duration.
  bool _sameLocalFactsShownState(Object? before, Object? after) {
    if (identical(before, after)) return true;
    final beforeFacts = before is _LocalFileFacts ? before : null;
    final afterFacts = after is _LocalFileFacts ? after : null;
    final beforeEntry = before is _LocalDirEntry ? before : null;
    final afterEntry = after is _LocalDirEntry ? after : null;
    final beforePresent =
        beforeFacts != null ||
        (beforeEntry != null && beforeEntry.isFile && beforeEntry.length > 0);
    final afterPresent =
        afterFacts != null ||
        (afterEntry != null && afterEntry.isFile && afterEntry.length > 0);
    if (beforePresent != afterPresent) return false;
    final beforeLength = beforeFacts?.length ?? beforeEntry?.length ?? 0;
    final afterLength = afterFacts?.length ?? afterEntry?.length ?? 0;
    if (beforeLength != afterLength) return false;
    final beforeMtime = beforeFacts?.mtimeUs ?? beforeEntry?.mtimeUs ?? 0;
    final afterMtime = afterFacts?.mtimeUs ?? afterEntry?.mtimeUs ?? 0;
    if (beforeMtime != afterMtime) return false;
    final beforeIsFile = beforeFacts != null || (beforeEntry?.isFile ?? false);
    final afterIsFile = afterFacts != null || (afterEntry?.isFile ?? false);
    if (beforeIsFile != afterIsFile) return false;
    return beforeFacts?.wavDurationMs == afterFacts?.wavDurationMs;
  }

  /// Shown keys of [dir]: normalized `exportedPaths ∪ localPathsByFileId.values`
  /// plus the canonical `<id>.opus` sibling of each.
  ///
  /// Copies both catalogue collections first so a concurrent precise update
  /// during a yield cannot invalidate the iteration; yields every
  /// [_localFactsTailYieldEntries] processed paths and returns null when
  /// [stopped] reports the pass abandoned.
  Future<Set<String>?> _shownLocalFactKeysInDir(
    String dir,
    bool Function() stopped,
  ) async {
    final keys = <String>{};
    void add(String path) {
      final lookup = _localFactsPathOf(path);
      if (lookup.dir != dir) return;
      keys.add(lookup.key);
      final id = lookup.id;
      if (id == null) return;
      final canonicalName = '$id.opus';
      if (lookup.base == canonicalName) return;
      keys.add(
        lookup.dir.endsWith('/')
            ? '${lookup.dir}$canonicalName'
            : '${lookup.dir}/$canonicalName',
      );
    }

    const yieldEvery = RecorderController._localFactsTailYieldEntries;
    final exported = exportedPaths.toList();
    for (var i = 0; i < exported.length; i++) {
      add(exported[i]);
      if ((i + 1) % yieldEvery == 0) {
        await Future<void>.delayed(Duration.zero);
        if (stopped()) return null;
      }
    }
    final localValues = localPathsByFileId.values.toList();
    for (var i = 0; i < localValues.length; i++) {
      add(localValues[i]);
      if ((i + 1) % yieldEvery == 0) {
        await Future<void>.delayed(Duration.zero);
        if (stopped()) return null;
      }
    }
    return keys;
  }

  void _logLocalFactsReconcileError(String dir, String errorClass) {
    final key = '$dir\t$errorClass';
    if (_localFactsReconcileErrorDirs.add(key)) {
      debugPrint('[LocalFacts] reconcile $errorClass failed for $dir');
    }
  }

  void _clearLocalFactsReconcileErrors(String dir) {
    final prefix = '$dir\t';
    _localFactsReconcileErrorDirs.removeWhere(
      (key) => key.startsWith(prefix),
    );
  }

  /// Schedules one reconciliation pass on the next microtask; no timer, and
  /// never when a pass is already scheduled, running or queued.
  void _scheduleLocalFactsReconcile() {
    if (_disposed ||
        _localFactsReconcileScheduled ||
        _localFactsReconcileRunning ||
        _localFactsReconcileQueued) {
      return;
    }
    _localFactsReconcileScheduled = true;
    Future.microtask(() {
      if (!_localFactsReconcileScheduled) return;
      _localFactsReconcileScheduled = false;
      unawaited(_requestLocalFactsReconcile());
    });
  }

  /// Request rule after one read entry's candidates.
  ///
  /// A read that left rows unknown asks again once the last attempt is older
  /// than the time-to-live (a failed pass must not be retried every frame);
  /// a fully decided read asks once the last successful pass is that old.
  void _maybeRequestLocalFactsReconcile({required bool legacy}) {
    if (_disposed) return;
    final now = _now();
    bool elapsed(DateTime? at) =>
        at == null ||
        now.difference(at) >= RecorderController._localFactsReconcileTtl;
    if (legacy) {
      if (!_localFactsReadUnknown) return;
      if (!elapsed(_localFactsLastReconcileAttemptAt)) return;
      _scheduleLocalFactsReconcile();
      return;
    }
    if (_localFactsReadUnknown) {
      if (!elapsed(_localFactsLastReconcileAttemptAt)) return;
    } else if (!elapsed(_localFactsLastReconcileAt)) {
      return;
    }
    _scheduleLocalFactsReconcile();
  }

  /// Single-flight reconciliation with at most one trailing pass.
  Future<void> _requestLocalFactsReconcile() async {
    if (_disposed) return;
    if (_localFactsReconcileRunning) {
      _localFactsReconcileQueued = true;
      await (_localFactsReconcileQueuedDone ??= Completer<void>()).future;
      return;
    }
    _localFactsReconcileRunning = true;
    final runId = ++_localFactsReconcileRunId;
    final starter = (_localFactsReconcileDone = Completer<void>());
    var firstPass = true;
    try {
      while (true) {
        _localFactsReconcileQueued = false;
        final waitersForPreviousPass = _localFactsReconcileQueuedDone;
        _localFactsReconcileQueuedDone = null;
        var trailing = false;
        try {
          trailing = await _runLocalFactsReconcilePass(runId);
        } catch (error) {
          debugPrint('[LocalFacts] reconciliation pass failed: $error');
        }
        if (_disposed || runId != _localFactsReconcileRunId) return;
        if (firstPass) {
          firstPass = false;
          if (!starter.isCompleted) starter.complete();
        }
        final waiters = waitersForPreviousPass;
        if (waiters != null && !waiters.isCompleted) waiters.complete();
        if (_localFactsReconcileQueued || trailing) continue;
        _localFactsReconcileRunning = false;
        _localFactsReconcileQueued = false;
        _localFactsReconcileDone = null;
        _localFactsReconcileQueuedDone = null;
        return;
      }
    } finally {
      if (!_disposed &&
          runId == _localFactsReconcileRunId &&
          _localFactsReconcileRunning) {
        _localFactsReconcileRunning = false;
        _localFactsReconcileQueued = false;
        _localFactsReconcileDone = null;
        _localFactsReconcileQueuedDone = null;
      }
    }
  }

  /// One reconciliation pass (steps 1-6). Returns whether a dir asked for a
  /// trailing pass.
  Future<bool> _runLocalFactsReconcilePass(int runId) async {
    final epoch = _localFactsReconcileEpoch;
    final startSeq = _localFactsPreciseSeq;
    final scanId = ++_localFactsScanCounter;
    _localFactsActiveScanStarts.add(startSeq);
    bool stopped() =>
        _disposed ||
        epoch != _localFactsReconcileEpoch ||
        runId != _localFactsReconcileRunId;
    final reservedScanDirs = <String>[];
    try {
      final dirs = <String>[];
      final seen = <String>{};
      void addDir(String dir) {
        final normalized = p.normalize(p.absolute(dir));
        if (seen.add(normalized)) dirs.add(normalized);
      }

      try {
        final exportDir = await _localExportDirectory();
        if (stopped()) return false;
        addDir(exportDir.path);
      } catch (_) {}
      if (stopped()) return false;
      void addLookupDir(String path) {
        final dir = _localFactsPathOf(path).dir;
        if (seen.add(dir)) dirs.add(dir);
      }

      for (final path in exportedPaths) {
        addLookupDir(path);
      }
      for (final path in localPathsByFileId.values) {
        addLookupDir(path);
      }
      for (final dir in _localDirSnapshots.keys) {
        if (seen.add(dir)) dirs.add(dir);
      }
      for (final dir in dirs) {
        _localFactsLatestScanId[dir] = scanId;
        reservedScanDirs.add(dir);
      }
      final results = <_LocalDirScanResult>[];
      for (final dir in dirs) {
        final scan = await _scanLocalExportDirectory(dir, abort: stopped);
        if (scan.outcome == _LocalScanOutcome.aborted && stopped()) {
          return false;
        }
        results.add(scan);
      }
      if (stopped()) return false;
      final hook = localFactsScanHook;
      if (hook != null) {
        try {
          await hook();
        } catch (error) {
          debugPrint('[LocalFacts] scan hook failed: $error');
          _localFactsLastReconcileAttemptAt = _now();
          return false;
        }
      }
      if (stopped()) return false;
      var anyTrailing = false;
      var allFull = true;
      var notifyNeeded = false;
      for (final scan in results) {
        if (stopped()) return false;
        final dir = scan.dir;
        final outcome = scan.outcome;
        if (outcome == _LocalScanOutcome.aborted) {
          anyTrailing = true;
          allFull = false;
          continue;
        }
        if (outcome == _LocalScanOutcome.listError) {
          _logLocalFactsReconcileError(dir, 'list');
          allFull = false;
          continue;
        }
        if (outcome == _LocalScanOutcome.secondStatError) {
          _logLocalFactsReconcileError(dir, 'stat');
          allFull = false;
          continue;
        }
        if (outcome == _LocalScanOutcome.changed) {
          anyTrailing = true;
          allFull = false;
          continue;
        }
        _LocalScanFacts? scanFacts;
        if (outcome == _LocalScanOutcome.listed) {
          scanFacts = await _buildScanFacts(scan);
          if (stopped()) return false;
          if (_currentOwnershipId != null && _exportIndexSettledForAdoption()) {
            final adoptPaths = <String>[];
            for (final path in exportedPaths) {
              final lookup = _localFactsPathOf(path);
              if (lookup.dir == dir &&
                  scanFacts.factsByPath.containsKey(lookup.key)) {
                adoptPaths.add(path);
              }
            }
            if (adoptPaths.isNotEmpty) {
              await _adoptLegacyCatalogPaths(
                adoptPaths,
                scannedFacts: scanFacts.factsByPath,
                abort: stopped,
              );
              if (stopped()) return false;
            }
          }
        }
        final shownKeys = await _shownLocalFactKeysInDir(dir, stopped);
        if (shownKeys == null || stopped()) return false;
        final before = <String, Object?>{};
        final shownList = shownKeys.toList();
        const tailYield = RecorderController._localFactsTailYieldEntries;
        for (var i = 0; i < shownList.length; i++) {
          final key = shownList[i];
          before[key] = _localFactsShownStateFor(key);
          if ((i + 1) % tailYield == 0) {
            await Future<void>.delayed(Duration.zero);
            if (stopped()) return false;
          }
        }
        final result = _publishLocalFactsScan(
          scan,
          startSeq,
          scanId,
          epoch,
          scanFacts: scanFacts,
        );
        if (stopped()) return false;
        if (result.trailing) anyTrailing = true;
        if (result.skippedNewer) {
          // A superseded scan only counts as full when the newer scan that
          // owns the directory has actually published; an in-flight or
          // abandoned newer scan leaves the directory unpublished.
          final latest = _localFactsLatestScanId[dir] ?? scanId;
          final publishedId = _localFactsPublishedScanId[dir] ?? 0;
          if (publishedId < latest) allFull = false;
        } else if (!(result.published && result.entriesFull)) {
          allFull = false;
        }
        if (!result.published) continue;
        _clearLocalFactsReconcileErrors(dir);
        // Files whose record can only be matched to the disk by content are
        // fingerprinted here, off the read path: the publish above already
        // shows their facts, and the notify decision below must see the
        // settled verdict rather than an undecided row.
        await _proveRecordedOwnership(
          shownKeys,
          (key) => _localFileFacts[key],
          _localFactsInventory(),
          stopped: stopped,
        );
        if (stopped()) return false;
        Map<int, OfflineFileEntry>? inventory;
        Map<int, OfflineFileEntry> inventoryOnce() {
          final existing = inventory;
          if (existing != null) return existing;
          final map = <int, OfflineFileEntry>{};
          for (final file in files) {
            if (!map.containsKey(file.fileId)) map[file.fileId] = file;
          }
          inventory = map;
          return map;
        }

        for (final key in shownKeys) {
          if (!_sameLocalFactsShownState(
            before[key],
            _localFactsShownStateFor(key),
          )) {
            notifyNeeded = true;
          }
          if (_localFactsReadStatusByKey[key] == LocalCopyStatus.unknown) {
            final verdict = _publishMemoryVerdict(key, inventoryOnce());
            if (verdict != LocalCopyStatus.unknown) {
              notifyNeeded = true;
              _localFactsReadStatusByKey[key] = verdict;
            }
          }
        }
      }
      if (stopped()) return false;
      _localFactsReconcileCount++;
      final now = _now();
      _localFactsLastReconcileAttemptAt = now;
      if (allFull) _localFactsLastReconcileAt = now;
      if (notifyNeeded && !stopped()) notifyListeners();
      return anyTrailing;
    } finally {
      _unregisterLocalFactsScanStart(startSeq);
      // A pass that ends without publishing a directory does not own it: drop
      // its reservation so an older in-flight scan may still publish instead
      // of being skipped as superseded. Directories this pass published, or
      // that a newer scan has re-claimed, keep their reservation.
      for (final dir in reservedScanDirs) {
        if (_localFactsLatestScanId[dir] == scanId &&
            (_localFactsPublishedScanId[dir] ?? 0) != scanId) {
          _localFactsLatestScanId.remove(dir);
        }
      }
    }
  }

  /// Test seam body: abandons any in-flight pass and runs one fresh full pass
  /// with a new epoch/run id and scan id in the caller's zone.
  Future<void> _reconcileLocalFileFactsSeam() async {
    if (_disposed) return;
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
    final myRun = _localFactsReconcileRunId;
    _localFactsReconcileRunning = true;
    try {
      await _runLocalFactsReconcilePass(myRun);
    } finally {
      if (!_disposed && myRun == _localFactsReconcileRunId) {
        final pendingDone = _localFactsReconcileDone;
        _localFactsReconcileDone = null;
        if (pendingDone != null && !pendingDone.isCompleted) {
          pendingDone.complete();
        }
        final pendingQueued = _localFactsReconcileQueuedDone;
        _localFactsReconcileQueuedDone = null;
        if (pendingQueued != null && !pendingQueued.isCompleted) {
          pendingQueued.complete();
        }
        _localFactsReconcileRunning = false;
        _localFactsReconcileQueued = false;
      }
    }
  }
}
