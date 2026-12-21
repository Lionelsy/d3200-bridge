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
        final oldItems = <int, WifiExportPlanItem>{};
        if (previous != null && p.equals(previous.targetDir, outDir.path)) {
          for (final item in previous.items) {
            oldItems[item.fileId] = item;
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
          final oldCommitted = oldItems[file.fileId]?.committedBytes;
          int? committed;
          if (oldCommitted != null && oldCommitted == payloadBytes) {
            final onDisk = await _lengthOrNull(
              p.join(outDir.path, '${file.fileId}.opus'),
            );
            if (onDisk == oldCommitted) committed = oldCommitted;
          }
          items.add(
            WifiExportPlanItem(
              fileId: file.fileId,
              payloadBytes: payloadBytes,
              committedBytes: committed,
            ),
          );
        }
        final plan = WifiExportPlan(targetDir: outDir.path, items: items);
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

  Future<void> _recordCommit(
    int attemptToken,
    int fileId,
    int bytes,
    int payloadBytes, {
    required int sessionToken,
  }) async {
    final plan = _plan;
    if (plan == null || !_ownsAttempt(attemptToken)) return;
    final epoch = _planEpoch;
    if (bytes != payloadBytes) {
      _log('Commit length mismatch for $fileId: $bytes/$payloadBytes');
    }
    await _serializeJournal(() async {
      if (!_isLatestSession(sessionToken) ||
          !_ownsAttempt(attemptToken) ||
          epoch != _planEpoch ||
          _plan == null) {
        return;
      }
      final currentPlan = _plan!;
      final next = currentPlan.withCommitted(fileId, bytes);
      try {
        await _writeJournalRaw(next);
      } catch (e) {
        throw WifiExportFailure(wifiExportGenericText, e);
      }
      if (epoch != _planEpoch) {
        // A discard landed while this commit write was in flight: never
        // restore the discarded plan, and remove the journal the stale write
        // recreated when the discard is still the latest plan boundary.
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
}
