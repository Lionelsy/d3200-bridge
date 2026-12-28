part of '../recorder_controller.dart';

/// Snapshot of the id-keyed (and preferred-path-keyed) transcript state taken
/// at the top of [RecorderController.deleteLocalExports].
///
/// A same-id survivor (`keepId`) must keep its state even when a late ASR
/// write for the deleted take lands while the delete is in flight; the
/// snapshot restores exactly what existed before the call.
class _TranscriptDeleteSnapshot {
  const _TranscriptDeleteSnapshot({
    required this.finalToken,
    required this.ownerToken,
    required this.byFileIdText,
    required this.segmentsByFileId,
    required this.aliasesByFileId,
    required this.metadataFile,
    required this.translationFile,
    required this.preferredPath,
    required this.byPathText,
    required this.segmentsByPath,
    required this.aliasesByPath,
    required this.authorToken,
    required this.authorPath,
    required this.writeSeq,
    required this.aliasGlobalSeq,
    required this.aliasPathSeq,
  });

  final int? finalToken;
  final int? ownerToken;
  final String? byFileIdText;
  final List<TranscriptSegment>? segmentsByFileId;
  final Map<String, String>? aliasesByFileId;
  final TranscriptMetadata? metadataFile;
  final RecordingTranslation? translationFile;
  final String? preferredPath;
  final String? byPathText;
  final List<TranscriptSegment>? segmentsByPath;
  final Map<String, String>? aliasesByPath;

  /// Author of the snapshotted id-keyed transcript text (take token, 0 for a
  /// non-take writer, null when unknown).
  final int? authorToken;

  /// Path the snapshotted id-keyed author mirrored the text into, if any.
  final String? authorPath;

  /// Id-keyed transcript write stamp at snapshot time.
  final int writeSeq;

  /// Speaker alias write stamps at snapshot time (global and preferred path).
  final int aliasGlobalSeq;
  final int aliasPathSeq;
}

extension _RecorderControllerTranscriptRevocation on RecorderController {
  /// Takes the pre-delete transcript snapshot for the ids of [selected].
  ///
  /// Read-only and synchronous: it must be the first action of
  /// [deleteLocalExports], before any refusal gate or await.
  Map<int, _TranscriptDeleteSnapshot> _snapshotTranscriptStateForDelete(
    Set<String> selected,
  ) {
    final snapshot = <int, _TranscriptDeleteSnapshot>{};
    for (final path in selected) {
      final id = ExportCatalog.fileIdFromPath(path);
      if (id == null || snapshot.containsKey(id)) continue;
      final preferredPath = localPathsByFileId[id];
      final aliasesById = speakerAliasesByFileId[id];
      final aliasesByPreferred = preferredPath == null
          ? null
          : speakerAliasesByPath[preferredPath];
      snapshot[id] = _TranscriptDeleteSnapshot(
        finalToken: _asrFinalTokenByFileId[id],
        ownerToken: _asrFileOwnerTokenByFileId[id],
        byFileIdText: transcriptsByFileId[id],
        segmentsByFileId: transcriptSegmentsByFileId[id],
        aliasesByFileId: aliasesById == null
            ? null
            : Map<String, String>.from(aliasesById),
        metadataFile: _transcriptMetadata['file:$id'],
        translationFile: _recordingTranslations['file:$id'],
        preferredPath: preferredPath,
        byPathText: preferredPath == null
            ? null
            : transcriptsByPath[preferredPath],
        segmentsByPath: preferredPath == null
            ? null
            : transcriptSegmentsByPath[preferredPath],
        aliasesByPath: aliasesByPreferred == null
            ? null
            : Map<String, String>.from(aliasesByPreferred),
        authorToken: _idTranscriptAuthorTokenByFileId[id],
        authorPath: _idTranscriptAuthorPathByFileId[id],
        writeSeq: _idTranscriptWriteSeqByFileId[id] ?? 0,
        aliasGlobalSeq: _transcriptAliasWriteSeq,
        aliasPathSeq: preferredPath == null
            ? 0
            : (_transcriptAliasWriteSeqByPath[preferredPath] ?? 0),
      );
    }
    return snapshot;
  }

  /// The single guarded entry for every ASR-authored transcript write.
  ///
  /// Returns false (and logs one count-only line) when the write belongs to a
  /// revoked take token, to a take at or below the file's reuse floor, to an
  /// offline job whose path or id was deleted after it claimed, or to a
  /// path-only writer targeting a deleted path. A permitted call carrying a
  /// non-null [path] clears that path's revocation so a legitimately
  /// re-written path is usable by path-only writers again.
  bool _transcriptWriteAllowed({
    int takeToken = 0,
    int? fileId,
    String? path,
    int deleteSeqFloor = -1,
    required String source,
  }) {
    var allowed = true;
    if (takeToken != 0) {
      if (_revokedAsrTokens.contains(takeToken)) {
        allowed = false;
      } else if (fileId != null) {
        final floor = _asrFileReuseFloorOrderByFileId[fileId];
        if (floor != null) {
          // Raw order only: never mint an order for an unseen token.
          final rawOrder = _asrTokenOrder[takeToken] ?? 0;
          if (rawOrder == 0 || rawOrder <= floor) allowed = false;
        }
      }
    } else if (deleteSeqFloor >= 0) {
      final pathSeq = path == null ? 0 : (_transcriptPathDeleteSeq[path] ?? 0);
      final idSeq = fileId == null ? 0 : (_transcriptIdDeleteSeq[fileId] ?? 0);
      final latest = pathSeq > idSeq ? pathSeq : idSeq;
      if (latest > deleteSeqFloor) allowed = false;
    } else if (path != null && _revokedTranscriptPaths.contains(path)) {
      allowed = false;
    }
    if (!allowed) {
      stderr.writeln(
        '[Asr] transcript write dropped source=$source token=$takeToken '
        'file=${fileId ?? "-"}',
      );
      return false;
    }
    if (path != null) _revokedTranscriptPaths.remove(path);
    return true;
  }

  void _trimRevokedTranscriptPaths() {
    while (_revokedTranscriptPaths.length >
        RecorderController._revokedTranscriptPathsMaxEntries) {
      _revokedTranscriptPaths.remove(_revokedTranscriptPaths.first);
    }
  }

  void _trimTranscriptDeleteSeqMaps() {
    while (_transcriptPathDeleteSeq.length >
        RecorderController._transcriptDeleteSeqMaxEntries) {
      _transcriptPathDeleteSeq.remove(_transcriptPathDeleteSeq.keys.first);
    }
    while (_transcriptIdDeleteSeq.length >
        RecorderController._transcriptDeleteSeqMaxEntries) {
      _transcriptIdDeleteSeq.remove(_transcriptIdDeleteSeq.keys.first);
    }
  }

  void _recordTranscriptPathDeleteSeq(String path) {
    _transcriptPathDeleteSeq[path] = ++_transcriptDeleteSeq;
    _revokedTranscriptPaths.add(path);
  }

  void _trimIdTranscriptTracking() {
    const maxEntries = RecorderController._idTranscriptTrackingMaxEntries;
    while (_idTranscriptAuthorTokenByFileId.length > maxEntries) {
      _idTranscriptAuthorTokenByFileId.remove(
        _idTranscriptAuthorTokenByFileId.keys.first,
      );
    }
    while (_idTranscriptWriteSeqByFileId.length > maxEntries) {
      _idTranscriptWriteSeqByFileId.remove(
        _idTranscriptWriteSeqByFileId.keys.first,
      );
    }
    while (_idTranscriptAuthorPathByFileId.length > maxEntries) {
      _idTranscriptAuthorPathByFileId.remove(
        _idTranscriptAuthorPathByFileId.keys.first,
      );
    }
  }

  /// Records the author of the id-keyed transcript state written for [fileId].
  ///
  /// [authorToken] is the take token for a take write and 0 for a non-take
  /// writer (offline transcription). [path] is the path the same write
  /// mirrored into `transcriptsByPath`, when any.
  void _noteIdTranscriptWrite({
    required int fileId,
    required int authorToken,
    required String? path,
  }) {
    if (fileId <= 0) return;
    _idTranscriptWriteSeqByFileId[fileId] = ++_idTranscriptWriteSeq;
    _idTranscriptAuthorTokenByFileId[fileId] = authorToken;
    if (path == null) {
      _idTranscriptAuthorPathByFileId.remove(fileId);
    } else {
      _idTranscriptAuthorPathByFileId[fileId] = path;
    }
    _trimIdTranscriptTracking();
  }

  void _clearIdTranscriptTracking(int fileId) {
    _idTranscriptAuthorTokenByFileId.remove(fileId);
    _idTranscriptAuthorPathByFileId.remove(fileId);
    _idTranscriptWriteSeqByFileId.remove(fileId);
  }

  /// Drops every id-keyed transcript map entry and its author tracking.
  void _clearIdKeyedTranscriptState(int id) {
    transcriptsByFileId.remove(id);
    transcriptSegmentsByFileId.remove(id);
    speakerAliasesByFileId.remove(id);
    _transcriptMetadata.remove('file:$id');
    _recordingTranslations.remove('file:$id');
    _asrFinalTokenByFileId.remove(id);
    _asrFileOwnerTokenByFileId.remove(id);
    _clearIdTranscriptTracking(id);
  }

  void _noteSpeakerAliasWrite({required String path, int? fileId}) {
    final seq = ++_transcriptAliasWriteSeq;
    _transcriptAliasWriteSeqByPath[path] = seq;
    while (_transcriptAliasWriteSeqByPath.length >
        RecorderController._transcriptAliasWriteSeqMaxEntries) {
      _transcriptAliasWriteSeqByPath.remove(
        _transcriptAliasWriteSeqByPath.keys.first,
      );
    }
    if (fileId != null) {
      _transcriptAliasWriteSeqByFileId[fileId] = seq;
      while (_transcriptAliasWriteSeqByFileId.length >
          RecorderController._transcriptAliasWriteSeqMaxEntries) {
        _transcriptAliasWriteSeqByFileId.remove(
          _transcriptAliasWriteSeqByFileId.keys.first,
        );
      }
    }
  }

  /// Whether a rename on a non-deleted path of [id] landed after [sinceSeq].
  bool _survivorAliasRenamedInWindow({
    required int id,
    required Set<String> deletedPaths,
    required String? preferredPath,
    required int sinceSeq,
  }) {
    for (final entry in _transcriptAliasWriteSeqByPath.entries) {
      if (entry.value <= sinceSeq) continue;
      if (deletedPaths.contains(entry.key)) continue;
      if (entry.key == preferredPath ||
          ExportCatalog.fileIdFromPath(entry.key) == id) {
        return true;
      }
    }
    return false;
  }

  /// Adds [tokens] to the revoked set and drops every live/pending write right
  /// of them. Callers handle the rebuild of the survivor's state separately.
  void _applyRevokedTokens(Iterable<int> tokens) {
    final revoked = <int>{};
    for (final token in tokens) {
      if (token == 0) continue;
      revoked.add(token);
      _revokedAsrTokens.add(token);
    }
    while (_revokedAsrTokens.length >
        RecorderController._revokedAsrTokensMaxEntries) {
      _revokedAsrTokens.remove(_revokedAsrTokens.first);
    }
    if (revoked.isEmpty) return;
    for (final token in revoked) {
      _pendingAsrFinals.remove(token);
      _preservedTakeTranscriptByToken.remove(token);
      _asrResumePrefixByToken.remove(token);
      _asrFinalizedTokens.remove(token);
      _asrNotifiedTakeTokens.remove(token);
    }
    _asrFileOwnerTokenByFileId.removeWhere(
      (_, token) => revoked.contains(token),
    );
    _asrFinalTokenByFileId.removeWhere((_, token) => revoked.contains(token));
    _liveAsrIssueByFileId.removeWhere(
      (_, issue) => revoked.contains(issue.token),
    );
    final liveToken = _livePartialTakeToken;
    if (liveToken != null && revoked.contains(liveToken)) {
      // No extra notify: delete notifies once at the end.
      _livePartialTakeToken = null;
      _livePartialText = '';
      _livePartialSegments = null;
      _livePartialDraftText = '';
      _livePartialResultPartial = false;
    }
  }

  /// Revokes the path-attributed tokens of a deleted export while a same-id
  /// survivor keeps its id-keyed state (`keepId`).
  ///
  /// Deleted paths receive a delete sequence and a path revocation only; no id
  /// sequence or floor, and no id-map clear unless the snapshotted id-keyed
  /// text was authored by a deleted take or by an offline transcription of a
  /// deleted path.
  void _revokeTranscriptsForKeepIdDelete({
    required int id,
    required Set<String> deletedPaths,
    _TranscriptDeleteSnapshot? snapshot,
  }) {
    if (deletedPaths.isEmpty) return;
    for (final path in deletedPaths) {
      _recordTranscriptPathDeleteSeq(path);
    }
    _trimRevokedTranscriptPaths();
    _trimTranscriptDeleteSeqMaps();

    final ledgerTakes = _takeIdentity.takes;
    bool attributedByLedger(int token) => ledgerTakes.any(
      (take) =>
          take.token == token &&
          take.exactPath != null &&
          deletedPaths.contains(take.exactPath),
    );
    bool attributedByPending(int token) {
      final pending = _pendingAsrFinals[token];
      return pending != null &&
          pending.path != null &&
          deletedPaths.contains(pending.path);
    }

    bool attributed(int token) =>
        attributedByLedger(token) || attributedByPending(token);

    final revoked = <int>{};
    for (final take in ledgerTakes) {
      if (take.token != 0 && attributedByLedger(take.token)) {
        revoked.add(take.token);
      }
    }
    for (final entry in _pendingAsrFinals.entries) {
      final pendingPath = entry.value.path;
      if (entry.key != 0 &&
          pendingPath != null &&
          deletedPaths.contains(pendingPath)) {
        revoked.add(entry.key);
      }
    }
    final ownerToken = _asrFileOwnerTokenByFileId[id];
    if (ownerToken != null && ownerToken != 0 && attributed(ownerToken)) {
      revoked.add(ownerToken);
    }
    final finalToken = _asrFinalTokenByFileId[id];
    if (finalToken != null && finalToken != 0 && attributed(finalToken)) {
      revoked.add(finalToken);
    }
    for (final token in _preservedTakeTranscriptByToken.keys) {
      if (token != 0 && attributed(token)) revoked.add(token);
    }
    for (final token in _asrResumePrefixByToken.keys) {
      if (token != 0 && attributed(token)) revoked.add(token);
    }

    _applyRevokedTokens(revoked);

    // Defensive path-keyed cleanup: a late write may have landed on a deleted
    // path after the per-candidate cleanup ran.
    for (final path in deletedPaths) {
      transcriptsByPath.remove(path);
      transcriptSegmentsByPath.remove(path);
      speakerAliasesByPath.remove(path);
      _transcriptMetadata.remove('path:$path');
      _recordingTranslations.remove('path:$path');
    }

    if (snapshot == null) return;

    final snapshotAuthor = snapshot.authorToken;
    final currentAuthor = _idTranscriptAuthorTokenByFileId[id];
    final currentAuthorPath = _idTranscriptAuthorPathByFileId[id];
    final wroteInWindow =
        (_idTranscriptWriteSeqByFileId[id] ?? 0) != snapshot.writeSeq;
    final currentAuthorRevoked = currentAuthor != null &&
        currentAuthor != 0 &&
        revoked.contains(currentAuthor);
    // An offline (non-take) write whose author path is one of the deleted
    // paths belongs to the deleted recording, not to the same-id survivor.
    final currentIsDeletedPathOffline = currentAuthor == 0 &&
        currentAuthorPath != null &&
        deletedPaths.contains(currentAuthorPath);
    final survivorWroteLast =
        wroteInWindow && !currentAuthorRevoked && !currentIsDeletedPathOffline;
    final snapAuthorRevoked = snapshot.byFileIdText != null &&
        snapshotAuthor != null &&
        snapshotAuthor != 0 &&
        revoked.contains(snapshotAuthor);
    final snapAuthorDeletedPath = snapshot.byFileIdText != null &&
        snapshotAuthor == 0 &&
        snapshot.authorPath != null &&
        deletedPaths.contains(snapshot.authorPath);

    if ((snapAuthorRevoked || snapAuthorDeletedPath) && !survivorWroteLast) {
      // The token or the deleted path's offline job that authored the
      // snapshotted id-keyed state belonged to the deleted recording: it must
      // not pose as the survivor's transcript.
      final preferred = snapshot.preferredPath;
      // An offline write mirrors only into the path it transcribes, which is
      // deleted here: the surviving preferred path still carries its own
      // transcript, and the id (so its speaker aliases) survives the delete.
      // Both return to the snapshotted state instead of being removed.
      final survivorPath =
          snapAuthorRevoked ||
              preferred == null ||
              deletedPaths.contains(preferred)
          ? null
          : preferred;
      final currentAliasesByFileId = survivorPath == null
          ? null
          : speakerAliasesByFileId[id];
      _clearIdKeyedTranscriptState(id);
      if (survivorPath == null) {
        if (preferred != null && !deletedPaths.contains(preferred)) {
          // A deleted take's final resolves its write path through the id and
          // may have mirrored into the surviving preferred path: drop it.
          transcriptsByPath.remove(preferred);
          transcriptSegmentsByPath.remove(preferred);
          speakerAliasesByPath.remove(preferred);
        }
        return;
      }
      _restoreIdKeyedAliases(
        id,
        snapshot,
        deletedPaths: deletedPaths,
        current: currentAliasesByFileId,
      );
      _restorePreferredPathState(
        survivorPath,
        snapshot,
        aliasPathChanged:
            (_transcriptAliasWriteSeqByPath[survivorPath] ?? 0) !=
                snapshot.aliasPathSeq,
      );
      return;
    }

    if (survivorWroteLast) {
      // A non-revoked write landed after the snapshot: keep the current
      // id-keyed state instead of rolling it back. Revoked late writes were
      // already dropped above.
      final preferred = snapshot.preferredPath;
      if (!_survivorAliasRenamedInWindow(
        id: id,
        deletedPaths: deletedPaths,
        preferredPath: preferred,
        sinceSeq: snapshot.aliasGlobalSeq,
      )) {
        final aliasesByFileId = snapshot.aliasesByFileId;
        if (aliasesByFileId == null) {
          speakerAliasesByFileId.remove(id);
        } else {
          speakerAliasesByFileId[id] = Map<String, String>.from(
            aliasesByFileId,
          );
        }
      }
      if (preferred == null || deletedPaths.contains(preferred)) return;
      final authorPath = _idTranscriptAuthorPathByFileId[id];
      if (authorPath == preferred) {
        // The kept write mirrored into the preferred path; only a rename in
        // the window may still make its aliases differ from the snapshot.
        _restorePreferredPathAliases(
          preferred,
          snapshot,
          aliasPathChanged:
              (_transcriptAliasWriteSeqByPath[preferred] ?? 0) !=
                  snapshot.aliasPathSeq,
        );
        return;
      }
      if (snapAuthorRevoked) {
        // The snapshot's preferred path carried the deleted take's text and
        // the kept write did not mirror there: drop it.
        transcriptsByPath.remove(preferred);
        transcriptSegmentsByPath.remove(preferred);
        speakerAliasesByPath.remove(preferred);
        return;
      }
      _restorePreferredPathState(
        preferred,
        snapshot,
        aliasPathChanged:
            (_transcriptAliasWriteSeqByPath[preferred] ?? 0) !=
                snapshot.aliasPathSeq,
      );
      return;
    }

    _restoreTranscriptDeleteSnapshot(
      id,
      snapshot,
      deletedPaths: deletedPaths,
    );
  }

  /// Restores the snapshotted id-keyed state (and the preferred path's state
  /// when that path was not deleted) over any late write that landed during
  /// the delete. A snapshotted token that is itself revoked is never restored,
  /// and a survivor speaker rename that landed in the window is kept.
  void _restoreTranscriptDeleteSnapshot(
    int id,
    _TranscriptDeleteSnapshot snapshot, {
    required Set<String> deletedPaths,
  }) {
    final byFileIdText = snapshot.byFileIdText;
    if (byFileIdText == null) {
      transcriptsByFileId.remove(id);
    } else {
      transcriptsByFileId[id] = byFileIdText;
    }
    final segmentsByFileId = snapshot.segmentsByFileId;
    if (segmentsByFileId == null) {
      transcriptSegmentsByFileId.remove(id);
    } else {
      transcriptSegmentsByFileId[id] = segmentsByFileId;
    }
    if (!_survivorAliasRenamedInWindow(
      id: id,
      deletedPaths: deletedPaths,
      preferredPath: snapshot.preferredPath,
      sinceSeq: snapshot.aliasGlobalSeq,
    )) {
      final aliasesByFileId = snapshot.aliasesByFileId;
      if (aliasesByFileId == null) {
        speakerAliasesByFileId.remove(id);
      } else {
        speakerAliasesByFileId[id] = Map<String, String>.from(aliasesByFileId);
      }
    }
    final metadataFile = snapshot.metadataFile;
    if (metadataFile == null) {
      _transcriptMetadata.remove('file:$id');
    } else {
      _transcriptMetadata['file:$id'] = metadataFile;
    }
    final translationFile = snapshot.translationFile;
    if (translationFile == null) {
      _recordingTranslations.remove('file:$id');
    } else {
      _recordingTranslations['file:$id'] = translationFile;
    }
    final finalToken = snapshot.finalToken;
    if (finalToken == null || _revokedAsrTokens.contains(finalToken)) {
      _asrFinalTokenByFileId.remove(id);
    } else {
      _asrFinalTokenByFileId[id] = finalToken;
      while (_asrFinalTokenByFileId.length >
          RecorderController._asrFinalTokenMaxEntries) {
        _asrFinalTokenByFileId.remove(_asrFinalTokenByFileId.keys.first);
      }
    }
    final ownerToken = snapshot.ownerToken;
    if (ownerToken == null || _revokedAsrTokens.contains(ownerToken)) {
      _asrFileOwnerTokenByFileId.remove(id);
    } else {
      _asrFileOwnerTokenByFileId[id] = ownerToken;
      while (_asrFileOwnerTokenByFileId.length >
          RecorderController._asrFinalTokenMaxEntries) {
        _asrFileOwnerTokenByFileId.remove(
          _asrFileOwnerTokenByFileId.keys.first,
        );
      }
    }
    // Author tracking returns to the snapshotted state with the state itself.
    final authorToken = snapshot.authorToken;
    if (authorToken == null) {
      _idTranscriptAuthorTokenByFileId.remove(id);
    } else {
      _idTranscriptAuthorTokenByFileId[id] = authorToken;
    }
    final authorPath = snapshot.authorPath;
    if (authorPath == null) {
      _idTranscriptAuthorPathByFileId.remove(id);
    } else {
      _idTranscriptAuthorPathByFileId[id] = authorPath;
    }
    if (snapshot.writeSeq == 0) {
      _idTranscriptWriteSeqByFileId.remove(id);
    } else {
      _idTranscriptWriteSeqByFileId[id] = snapshot.writeSeq;
    }
    _trimIdTranscriptTracking();
    final preferred = snapshot.preferredPath;
    if (preferred == null || deletedPaths.contains(preferred)) return;
    _restorePreferredPathState(
      preferred,
      snapshot,
      aliasPathChanged:
          (_transcriptAliasWriteSeqByPath[preferred] ?? 0) !=
              snapshot.aliasPathSeq,
    );
  }

  /// Restores the id-keyed speaker aliases: from [snapshot], or from
  /// [current] (the state just before the id-keyed clear) when the user
  /// renamed a speaker on a surviving path of the id in the delete window.
  void _restoreIdKeyedAliases(
    int id,
    _TranscriptDeleteSnapshot snapshot, {
    required Set<String> deletedPaths,
    required Map<String, String>? current,
  }) {
    final renamedInWindow = _survivorAliasRenamedInWindow(
      id: id,
      deletedPaths: deletedPaths,
      preferredPath: snapshot.preferredPath,
      sinceSeq: snapshot.aliasGlobalSeq,
    );
    final aliasesByFileId = renamedInWindow
        ? current
        : snapshot.aliasesByFileId;
    if (aliasesByFileId == null) {
      speakerAliasesByFileId.remove(id);
    } else {
      speakerAliasesByFileId[id] = Map<String, String>.from(aliasesByFileId);
    }
  }

  /// Restores the preferred path's text and segments from [snapshot] and its
  /// aliases unless a rename touched that path in the delete window.
  void _restorePreferredPathState(
    String preferred,
    _TranscriptDeleteSnapshot snapshot, {
    required bool aliasPathChanged,
  }) {
    final byPathText = snapshot.byPathText;
    if (byPathText == null) {
      transcriptsByPath.remove(preferred);
    } else {
      transcriptsByPath[preferred] = byPathText;
    }
    final segmentsByPath = snapshot.segmentsByPath;
    if (segmentsByPath == null) {
      transcriptSegmentsByPath.remove(preferred);
    } else {
      transcriptSegmentsByPath[preferred] = segmentsByPath;
    }
    _restorePreferredPathAliases(
      preferred,
      snapshot,
      aliasPathChanged: aliasPathChanged,
    );
  }

  void _restorePreferredPathAliases(
    String preferred,
    _TranscriptDeleteSnapshot snapshot, {
    required bool aliasPathChanged,
  }) {
    if (aliasPathChanged) return;
    final aliasesByPath = snapshot.aliasesByPath;
    if (aliasesByPath == null) {
      speakerAliasesByPath.remove(preferred);
    } else {
      speakerAliasesByPath[preferred] = Map<String, String>.from(aliasesByPath);
    }
  }

  /// Revokes every token bound to a deleted recording when no same-id survivor
  /// keeps the id-keyed state (the id itself is gone).
  void _revokeTranscriptsForDeletedId({
    required int id,
    required Set<String> deletedPaths,
  }) {
    final ledgerTakes = _takeIdentity.takes;
    final tokens = <int>{};
    void addToken(int? token) {
      if (token != null && token != 0) tokens.add(token);
    }

    addToken(_asrFileOwnerTokenByFileId[id]);
    addToken(_asrFinalTokenByFileId[id]);
    for (final take in ledgerTakes) {
      if (take.token == 0) continue;
      if (take.fileId == id ||
          (take.exactPath != null && deletedPaths.contains(take.exactPath))) {
        addToken(take.token);
      }
    }
    for (final entry in _pendingAsrFinals.entries) {
      final pending = entry.value;
      if (pending.fileId == id ||
          (pending.path != null && deletedPaths.contains(pending.path))) {
        addToken(entry.key);
      }
    }
    for (final entry in _preservedTakeTranscriptByToken.entries) {
      if (entry.value.fileId == id ||
          _resolveFileIdForTakeToken(entry.key) == id) {
        addToken(entry.key);
      }
    }
    for (final token in _asrResumePrefixByToken.keys) {
      if (_resolveFileIdForTakeToken(token) == id) addToken(token);
    }
    final liveToken = _livePartialTakeToken;
    if (liveToken != null &&
        liveToken != 0 &&
        _resolveFileIdForTakeToken(liveToken) == id) {
      addToken(liveToken);
    }

    var priorOrder = 0;
    for (final token in tokens) {
      if (_revokedAsrTokens.contains(token)) continue;
      final order = _asrOrderOf(token);
      if (order > priorOrder) priorOrder = order;
    }
    if (priorOrder > 0) {
      final existing = _asrFileReuseFloorOrderByFileId[id] ?? 0;
      if (priorOrder > existing) {
        _asrFileReuseFloorOrderByFileId[id] = priorOrder;
      }
      while (_asrFileReuseFloorOrderByFileId.length >
          RecorderController._asrFinalTokenMaxEntries) {
        _asrFileReuseFloorOrderByFileId.remove(
          _asrFileReuseFloorOrderByFileId.keys.first,
        );
      }
    }

    _transcriptIdDeleteSeq[id] = ++_transcriptDeleteSeq;
    for (final path in deletedPaths) {
      _recordTranscriptPathDeleteSeq(path);
    }
    _trimRevokedTranscriptPaths();
    _trimTranscriptDeleteSeqMaps();

    _applyRevokedTokens(tokens);

    // Defensive path-keyed cleanup: a late write for this recording may have
    // landed on a deleted path after the per-candidate cleanup ran and before
    // this revoke pass.
    for (final path in deletedPaths) {
      transcriptsByPath.remove(path);
      transcriptSegmentsByPath.remove(path);
      speakerAliasesByPath.remove(path);
      _transcriptMetadata.remove('path:$path');
      _recordingTranslations.remove('path:$path');
    }
    _clearIdTranscriptTracking(id);
  }
}
