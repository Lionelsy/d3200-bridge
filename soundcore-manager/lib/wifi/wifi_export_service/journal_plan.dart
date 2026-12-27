part of '../wifi_export_service.dart';

extension _WifiExportJournalOps on WifiExportService {
  Future<T> _serializeJournal<T>(Future<T> Function() op) {
    final previous = _journalTail;
    final done = Completer<void>();
    _journalTail = done.future;
    return () async {
      await previous;
      try {
        return await op();
      } finally {
        if (!done.isCompleted) done.complete();
      }
    }();
  }

  Future<WifiExportPlan?> _loadJournal() => _serializeJournal(_loadJournalRaw);

  Future<WifiExportPlan?> _loadJournalRaw() async {
    try {
      return await journal.load().timeout(WifiExportService._journalIoTimeout);
    } catch (e) {
      _log('Journal load failed: ${e.runtimeType}');
      rethrow;
    }
  }

  Future<void> _writeJournalRaw(WifiExportPlan plan) async {
    try {
      await journal.write(plan).timeout(WifiExportService._journalIoTimeout);
    } catch (e) {
      _log('Journal write failed: ${e.runtimeType}');
      rethrow;
    }
  }

  Future<void> _clearJournalRawQuiet() async {
    try {
      await journal.clear().timeout(WifiExportService._journalIoTimeout);
    } catch (e) {
      _log('Journal clear failed: ${e.runtimeType}');
    }
  }

  Future<void> _clearJournalQuiet({int? sessionToken, int? runEpoch}) {
    return _serializeJournal(() async {
      if (sessionToken != null && !_isLatestSession(sessionToken)) return;
      if (runEpoch != null && _cancelEpoch != runEpoch) return;
      await _clearJournalRawQuiet();
    });
  }

  Future<WifiExportPlan> _seedPlan(
    List<OfflineFileEntry> files,
    Directory outDir, {
    required int sessionToken,
    required String? deviceId,
  }) async {
    final seenIds = <int>{};
    for (final file in files) {
      if (!seenIds.add(file.fileId)) {
        throw WifiExportFailure(
          wifiExportGenericText,
          StateError('Duplicate manifest file id'),
        );
      }
    }
    return _serializeJournal(() async {
      if (!_isLatestSession(sessionToken)) {
        throw WifiExportStateError(
          WifiExportErrorKind.cancelled,
          AppL10n.current.wifiErrorExportCancelled,
        );
      }
      final epoch = ++_planEpoch;
      _discardedEpoch = null;
      try {
        final previous = _plan ?? await _loadJournalRaw();
        final reusable = <int, WifiExportPlanItem>{};
        // A previous batch is only resumable for the device it was bound to:
        // a legacy journal (no deviceId) cannot prove which device produced
        // its committed files once a device is known.
        if (previous != null &&
            p.equals(previous.targetDir, outDir.path) &&
            previous.deviceId == deviceId) {
          for (final item in previous.items) {
            reusable[item.fileId] = item;
          }
        }
        final items = <WifiExportPlanItem>[];
        for (final file in files) {
          final payloadBytes = file.payloadBytes;
          if (payloadBytes <= 0 ||
              payloadBytes % OfflineFileEntry.payloadBytesPerFrame != 0) {
            _log('Skipping ${file.fileId}: invalid payload size $payloadBytes');
            continue;
          }
          final old = reusable[file.fileId];
          WifiExportPlanItem? kept;
          if (old != null && old.payloadBytes == payloadBytes) {
            final reconciled = await reconcileWifiExportItem(old, outDir.path);
            if (reconciled.isCommitted) kept = reconciled;
          }
          items.add(
            kept ??
                WifiExportPlanItem(
                  fileId: file.fileId,
                  payloadBytes: payloadBytes,
                ),
          );
        }
        final plan = WifiExportPlan(
          targetDir: outDir.path,
          items: items,
          deviceId: deviceId,
        );
        await _writeJournalRaw(plan);
        if (epoch == _planEpoch) {
          if (_isLatestSession(sessionToken)) {
            _plan = plan;
          }
        } else if (_discardedEpoch == _planEpoch && _plan == null) {
          // A discard landed while the seed write was in flight; remove the
          // journal that stale write may have recreated.
          await _clearJournalRawQuiet();
        }
        return plan;
      } on WifiExportFailure {
        rethrow;
      } catch (e) {
        throw WifiExportFailure(wifiExportGenericText, e);
      }
    });
  }

  int? _planPayloadBytes(WifiExportPlan plan, int fileId) {
    for (final item in plan.items) {
      if (item.fileId == fileId) return item.payloadBytes;
    }
    return null;
  }

  /// Records that the staged temp file of [fileId] is fully written (bytes and
  /// content digest) before the publish rename. A failed write fails closed so
  /// the caller deletes the staged file and never renames it.
  Future<void> _recordWritten(
    int attemptToken,
    int fileId,
    int bytes,
    String contentDigest, {
    int? targetModifiedUs,
    int? targetChangedUs,
    required int sessionToken,
  }) async {
    final plan = _plan;
    if (plan == null || !_ownsAttempt(attemptToken)) return;
    final epoch = _planEpoch;
    final payloadBytes = _planPayloadBytes(plan, fileId);
    if (payloadBytes == null) return;
    if (bytes != payloadBytes) {
      _log('Written length mismatch for $fileId: $bytes/$payloadBytes');
    }
    await _serializeJournal(() async {
      if (!_isLatestSession(sessionToken) ||
          !_ownsAttempt(attemptToken) ||
          epoch != _planEpoch ||
          _plan == null) {
        return;
      }
      final currentPlan = _plan!;
      final next = currentPlan.withWritten(
        fileId,
        bytes: bytes,
        contentDigest: contentDigest,
        targetModifiedUs: targetModifiedUs,
        targetChangedUs: targetChangedUs,
      );
      try {
        await _writeJournalRaw(next);
      } catch (e) {
        throw WifiExportFailure(wifiExportGenericText, e);
      }
      if (epoch != _planEpoch) {
        // A discard landed while this write was in flight: never restore the
        // discarded plan; remove the journal the stale write recreated when
        // the discard is still the latest plan boundary.
        if (_discardedEpoch == _planEpoch && _plan == null) {
          await _clearJournalRawQuiet();
        }
        return;
      }
      if (_ownsAttempt(attemptToken) && _isLatestSession(sessionToken)) {
        _plan = next;
      }
    });
  }

  /// Best-effort record that the target of [fileId] was published.
  ///
  /// Never throws: the file is already committed on disk, so a journal
  /// failure only logs and must not fail or block later items. The disk
  /// write is skipped when it cannot change pending recovery: the item
  /// completes the plan (the caller clears the journal, or a later recovery
  /// promotes the `written` record from the target digest and stat) or the
  /// item's committed state is unchanged. Only the in-memory plan then moves.
  Future<void> _recordPublished(
    int attemptToken,
    int fileId,
    int bytes,
    String contentDigest, {
    int? identity,
    int? sourceVersion,
    int? targetModifiedUs,
    int? targetChangedUs,
    required int sessionToken,
  }) async {
    final hasBinding =
        identity != null &&
        sourceVersion != null &&
        identity >= 1 &&
        sourceVersion >= 1;
    final boundIdentity = hasBinding ? identity : null;
    final boundVersion = hasBinding ? sourceVersion : null;
    try {
      final plan = _plan;
      if (plan == null || !_ownsAttempt(attemptToken)) return;
      final epoch = _planEpoch;
      await _serializeJournal(() async {
        if (!_isLatestSession(sessionToken) ||
            !_ownsAttempt(attemptToken) ||
            epoch != _planEpoch ||
            _plan == null) {
          return;
        }
        final currentPlan = _plan!;
        WifiExportPlanItem? currentItem;
        for (final item in currentPlan.items) {
          if (item.fileId == fileId) {
            currentItem = item;
            break;
          }
        }
        if (currentItem == null) return;
        final next = currentPlan.withPublished(
          fileId,
          bytes: bytes,
          contentDigest: contentDigest,
          identity: boundIdentity,
          sourceVersion: boundVersion,
          targetModifiedUs: targetModifiedUs,
          targetChangedUs: targetChangedUs,
        );
        WifiExportPlanItem? nextItem;
        for (final item in next.items) {
          if (item.fileId == fileId) {
            nextItem = item;
            break;
          }
        }
        if (nextItem == null) return;
        final changesRecovery =
            next.remainingCount != 0 &&
            nextItem.isCommitted != currentItem.isCommitted;
        if (changesRecovery) {
          try {
            await _writeJournalRaw(next);
          } catch (e) {
            _log('Published record write failed: ${e.runtimeType}');
          }
        }
        if (epoch != _planEpoch) {
          if (_discardedEpoch == _planEpoch && _plan == null) {
            await _clearJournalRawQuiet();
          }
          return;
        }
        if (_ownsAttempt(attemptToken) && _isLatestSession(sessionToken)) {
          _plan = next;
        }
      });
    } catch (e) {
      _log('Published record failed: ${e.runtimeType}');
    }
  }
}
