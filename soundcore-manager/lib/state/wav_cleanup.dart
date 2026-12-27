import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../audio/ogg_opus.dart';
import 'export_catalog.dart';

/// One top-level file under the exports directory that the cleanup inventory
/// knows about.
///
/// Final `.wav`/`.opus`/`.opus.bin` entries use the catalogue naming rules;
/// the transient `.wav.part[.N]` / `.opus.part[.N]` / `.opus.incomplete`
/// names are inventoried too even though the catalogue rejects them.
class WavCleanupEntry {
  const WavCleanupEntry({
    required this.path,
    required this.name,
    required this.fileId,
    required this.kind,
    required this.bytes,
    required this.modified,
  });

  final String path;
  final String name;
  final int? fileId;
  final WavCleanupEntryKind kind;
  final int bytes;
  final DateTime modified;

  bool get isWav => kind == WavCleanupEntryKind.wav;
  bool get isOpus => kind == WavCleanupEntryKind.opus;
}

enum WavCleanupEntryKind { wav, opus, rawOpus, incompleteOpus, partialWav }

/// Byte fingerprint of the raw Opus payload that a cleaned WAV was derived
/// from. The marker compares exactly this: length plus the first/last 64 B.
class WavCleanupOpusFingerprint {
  const WavCleanupOpusFingerprint({
    required this.bytes,
    required this.head,
    required this.tail,
  });

  final int bytes;
  final Uint8List head;
  final Uint8List tail;

  bool matches(WavCleanupOpusFingerprint other) =>
      bytes == other.bytes &&
      WavCleanup.sameBytes(head, other.head) &&
      WavCleanup.sameBytes(tail, other.tail);
}

/// Everything that was proven about one `.wav`/`.opus` pair before it may be
/// deleted. Keeping [opusModified]/[wavModified] lets the controller reject a
/// pair that changed between the dry-run and the delete.
class WavCleanupProof {
  const WavCleanupProof({
    required this.fingerprint,
    required this.wavBytes,
    required this.opusModified,
    required this.wavModified,
  });

  final WavCleanupOpusFingerprint fingerprint;
  final int wavBytes;
  final DateTime opusModified;
  final DateTime wavModified;

  int get opusBytes => fingerprint.bytes;
  Uint8List get opusHead => fingerprint.head;
  Uint8List get opusTail => fingerprint.tail;
}

class WavCleanupCandidate {
  const WavCleanupCandidate({
    required this.fileId,
    required this.wavPath,
    required this.opusPath,
    required this.label,
    required this.proof,
  });

  final int fileId;
  final String wavPath;
  final String opusPath;

  /// Label shown by the WAV row, kept so deleting the file does not lose the
  /// user's name. Empty when the canonical `<id>.wav` had no label.
  final String label;

  final WavCleanupProof proof;

  int get wavBytes => proof.wavBytes;

  /// Recording start time derived from the timestamp-shaped [fileId].
  ///
  /// Zero I/O: device file ids are Unix seconds (same range guard as
  /// `OfflineFileEntry.fileIdAsDate`). Null when the id is outside the
  /// plausible timestamp range; callers then fall back to the proven WAV
  /// mtime for display/ordering.
  DateTime? get recordedAt {
    if (fileId > 1e9 && fileId < 2e10) {
      return DateTime.fromMillisecondsSinceEpoch(fileId * 1000);
    }
    return null;
  }

  /// Duration implied by the proven WAV size: `(wavBytes - 44) * 20 / 1920`
  /// milliseconds. Zero I/O, so the cleanup sheet can label every candidate
  /// without touching the filesystem.
  Duration get audioDuration {
    final pcmBytes = wavBytes - WavCleanup.wavHeaderBytes;
    if (pcmBytes <= 0) return Duration.zero;
    return Duration(
      milliseconds:
          (pcmBytes * WavCleanup.frameDurationMs) ~/
          WavCleanup.pcmBytesPerFrame,
    );
  }
}

enum WavCleanupSkipReason {
  blocked,
  missingId,
  missingOpus,
  duplicateOpus,
  duplicateWav,
  notCatalogPath,
  opusEmpty,
  opusNotFrameAligned,
  opusIsOgg,
  wavTooSmall,
  wavHeaderMismatch,
  sizeMismatch,
  opusNewerThanWav,
  recordingLocked,
  playing,
  changedWhileChecking,
  unreadable,

  /// The device-side delete for this file id is still unresolved (a
  /// finalize-tail claim waiting for its exact copy). Deleting the local WAV
  /// now would race the pull that decides whether the device copy may go.
  deviceDeleteClaimed,
}

class WavCleanupSkip {
  const WavCleanupSkip({
    required this.fileId,
    required this.path,
    required this.reason,
  });

  final int? fileId;
  final String path;
  final WavCleanupSkipReason reason;
}

class WavCleanupPlan {
  const WavCleanupPlan({
    this.candidates = const [],
    this.skips = const [],
    this.wavCount = 0,
    this.wavBytes = 0,
    this.opusCount = 0,
    this.opusBytes = 0,
    this.incompleteCount = 0,
    this.incompleteBytes = 0,
    this.partialWavCount = 0,
    this.partialWavBytes = 0,
    this.rawOpusCount = 0,
    this.rawOpusBytes = 0,
    this.stalePartialCount = 0,
    this.stalePartialBytes = 0,
    this.blockedReason,
  });

  static const WavCleanupPlan empty = WavCleanupPlan();

  final List<WavCleanupCandidate> candidates;
  final List<WavCleanupSkip> skips;

  /// Every supported top-level `.wav`, including ones that cannot be cleaned.
  final int wavCount;
  final int wavBytes;

  /// Every canonical `<id>[_label].opus` (raw frame stream), whether or not it
  /// is paired with a cleanable WAV.
  final int opusCount;
  final int opusBytes;

  /// Leftover `<id>...opus.incomplete` / `.opus.part` / `.opus.part.<n>`
  /// slices. Statistics only: they are never WAV-pair candidates. A stale
  /// `.opus.part[.n]` may be removed by the `executePartialCleanup` path;
  /// `.opus.incomplete` is never deleted.
  final int incompleteCount;
  final int incompleteBytes;

  /// Leftover `<id>...wav.part` / `.wav.part.<n>` files written by [OpusWave]
  /// before its rename. Statistics only in the WAV-pair plan; stale ones may
  /// be deleted by the separate partial-file cleanup.
  final int partialWavCount;
  final int partialWavBytes;

  /// `<id>...opus.bin` device ciphertext. Statistics only; never playable.
  final int rawOpusCount;
  final int rawOpusBytes;

  /// `.wav.part` / `.opus.part` leftovers old enough for the separate partial
  /// cleanup ([WavCleanup.stalePartialEntries]). This is an estimate taken at
  /// scan time: the executor re-lists, re-checks the age and re-stats every
  /// file, so the actual deletion set may be smaller. Never a WAV-pair
  /// candidate and deliberately not part of [trackedBytes].
  final int stalePartialCount;
  final int stalePartialBytes;

  /// WAV + canonical Opus + incomplete Opus + partial WAV. Deliberately
  /// excludes `.opus.bin`, `.ogg` sidecars, markers and quarantine.
  int get trackedBytes =>
      wavBytes + opusBytes + incompleteBytes + partialWavBytes;

  /// Non-null when the whole action is refused (recording, transfer, ...).
  final String? blockedReason;

  int get reclaimableCount => candidates.length;
  int get reclaimableBytes =>
      candidates.fold(0, (total, candidate) => total + candidate.wavBytes);

  /// Candidates newest recording first.
  ///
  /// Pure: ordering uses [WavCleanupCandidate.recordedAt] and falls back to the
  /// proven WAV mtime. Ties keep the scan order so repeated builds are stable.
  List<WavCleanupCandidate> get candidatesNewestFirst {
    final indexed = [
      for (var i = 0; i < candidates.length; i++) (i, candidates[i]),
    ];
    indexed.sort((a, b) {
      final aTime = a.$2.recordedAt ?? a.$2.proof.wavModified;
      final bTime = b.$2.recordedAt ?? b.$2.proof.wavModified;
      final byTime = bTime.compareTo(aTime);
      return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
    });
    return [for (final entry in indexed) entry.$2];
  }
}

class WavCleanupOutcome {
  const WavCleanupOutcome({
    this.deleted = 0,
    this.freedBytes = 0,
    this.failed = const [],
    this.refusedReason,
  });

  final int deleted;
  final int freedBytes;
  final List<String> failed;
  final String? refusedReason;
}

/// Result of re-checking one candidate immediately before deletion.
class WavCleanupCheck {
  const WavCleanupCheck.pass(WavCleanupCandidate this.candidate) : skip = null;
  const WavCleanupCheck.fail(WavCleanupSkip this.skip) : candidate = null;

  final WavCleanupCandidate? candidate;
  final WavCleanupSkip? skip;

  bool get passed => candidate != null;
}

/// Fail-closed rules for deleting a derived `.wav` while keeping the raw
/// `.opus` beside it.
///
/// The controller owns every live/recording/playing decision; this class only
/// performs the filesystem proof. A candidate must be exactly one catalogue
/// WAV plus one raw Opus for the same id, with a 44-byte header that matches
/// [OpusWave]'s deterministic header for that Opus frame count.
class WavCleanup {
  WavCleanup._();

  static const int frameSize = 160;
  static const int pcmBytesPerFrame = 1920;
  static const int frameDurationMs = 20;
  static const int wavHeaderBytes = 44;

  static final RegExp _wavPartTemp = RegExp(r'\.wav\.part(?:\.\d+)?$');
  static final RegExp _opusPartTemp = RegExp(r'\.opus\.part(?:\.\d+)?$');

  /// Lists the first level of [exportsDirectory] once. Unsupported names,
  /// directories, links and entries whose stat fails are ignored.
  static Future<List<WavCleanupEntry>> entries(
    Directory exportsDirectory,
  ) async {
    final result = <WavCleanupEntry>[];
    if (!await exportsDirectory.exists()) return result;
    await for (final entity in exportsDirectory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      final WavCleanupEntryKind kind;
      if (_wavPartTemp.hasMatch(name)) {
        // OpusWave writes `<id>.wav.part` (or a numbered attempt temp) before
        // renaming it to the final WAV. A process kill can leave it behind;
        // the catalogue rules reject the name, so it is classified before
        // [ExportCatalog.isSupportedExportPath].
        kind = WavCleanupEntryKind.partialWav;
      } else if (name.endsWith('.opus.incomplete') ||
          _opusPartTemp.hasMatch(name)) {
        // A partial realtime/pull slice (or numbered BLE attempt temp) is
        // counted but not a WAV-pair candidate. A stale `.opus.part[.n]` may
        // be removed by the separate partial cleanup; `.opus.incomplete` is
        // never deleted. The catalogue rules do not accept either name, so
        // they are classified first.
        kind = WavCleanupEntryKind.incompleteOpus;
      } else if (!ExportCatalog.isSupportedExportPath(name)) {
        continue;
      } else if (name.endsWith('.wav')) {
        kind = WavCleanupEntryKind.wav;
      } else if (name.endsWith('.opus')) {
        kind = WavCleanupEntryKind.opus;
      } else if (name.endsWith('.opus.bin')) {
        kind = WavCleanupEntryKind.rawOpus;
      } else {
        continue;
      }
      try {
        result.add(
          WavCleanupEntry(
            path: entity.path,
            name: name,
            fileId: ExportCatalog.fileIdFromPath(name),
            kind: kind,
            bytes: await entity.length(),
            modified: await entity.lastModified(),
          ),
        );
      } catch (_) {
        // A file that vanished or cannot be stat'ed is never a candidate.
      }
    }
    result.sort((a, b) => a.path.compareTo(b.path));
    return result;
  }

  /// Groups [entries], applies the cheap gates, then reads the 44-byte WAV
  /// header plus the Opus head/tail (64 B each) only for plausible pairs.
  ///
  /// [blockedReason] disables every candidate but still reports the inventory
  /// and byte statistics. [isLocked]/[isPlaying] are controller-owned
  /// predicates; [isClaimed] marks a file id whose device-side delete is still
  /// unresolved (those WAVs are skipped, never candidates). [now] pins the
  /// stale-partial age rule so the plan's [WavCleanupPlan.stalePartialCount]
  /// is computed from the same listing and clock the caller used.
  static Future<WavCleanupPlan> evaluate({
    required Iterable<WavCleanupEntry> entries,
    required Map<int, String> catalogPaths,
    required String? blockedReason,
    required bool Function(int fileId, String wavPath, String opusPath)
    isLocked,
    required bool Function(int fileId, String path) isPlaying,
    bool Function(int fileId)? isClaimed,
    required DateTime now,
  }) async {
    final all = entries.toList(growable: false);
    final wavEntries = all.where((entry) => entry.isWav).toList();
    final wavCount = wavEntries.length;
    final wavBytes = wavEntries.fold<int>(
      0,
      (total, entry) => total + entry.bytes,
    );
    final opusEntries = all.where((entry) => entry.isOpus);
    final incompleteEntries = all.where(
      (entry) => entry.kind == WavCleanupEntryKind.incompleteOpus,
    );
    final partialWavEntries = all.where(
      (entry) => entry.kind == WavCleanupEntryKind.partialWav,
    );
    final rawOpusEntries = all.where(
      (entry) => entry.kind == WavCleanupEntryKind.rawOpus,
    );
    int sumBytes(Iterable<WavCleanupEntry> items) =>
        items.fold<int>(0, (total, entry) => total + entry.bytes);
    final opusStats = (count: opusEntries.length, bytes: sumBytes(opusEntries));
    final incompleteStats = (
      count: incompleteEntries.length,
      bytes: sumBytes(incompleteEntries),
    );
    final partialWavStats = (
      count: partialWavEntries.length,
      bytes: sumBytes(partialWavEntries),
    );
    final rawOpusStats = (
      count: rawOpusEntries.length,
      bytes: sumBytes(rawOpusEntries),
    );
    // Same listing, same clock as the executor's dry-run: the sheet may offer
    // the partial cleanup only when this is non-zero.
    final stalePartials = stalePartialEntries(all, now: now);
    final stalePartialStats = (
      count: stalePartials.length,
      bytes: sumBytes(stalePartials),
    );
    if (blockedReason != null) {
      return WavCleanupPlan(
        skips: [
          for (final entry in wavEntries)
            WavCleanupSkip(
              fileId: entry.fileId,
              path: entry.path,
              reason: WavCleanupSkipReason.blocked,
            ),
        ],
        wavCount: wavCount,
        wavBytes: wavBytes,
        opusCount: opusStats.count,
        opusBytes: opusStats.bytes,
        incompleteCount: incompleteStats.count,
        incompleteBytes: incompleteStats.bytes,
        partialWavCount: partialWavStats.count,
        partialWavBytes: partialWavStats.bytes,
        rawOpusCount: rawOpusStats.count,
        rawOpusBytes: rawOpusStats.bytes,
        stalePartialCount: stalePartialStats.count,
        stalePartialBytes: stalePartialStats.bytes,
        blockedReason: blockedReason,
      );
    }

    final byId = <int, List<WavCleanupEntry>>{};
    final skips = <WavCleanupSkip>[];
    for (final entry in all) {
      final id = entry.fileId;
      if (id == null) {
        if (entry.isWav) {
          skips.add(
            WavCleanupSkip(
              fileId: null,
              path: entry.path,
              reason: WavCleanupSkipReason.missingId,
            ),
          );
        }
        continue;
      }
      (byId[id] ??= <WavCleanupEntry>[]).add(entry);
    }

    final candidates = <WavCleanupCandidate>[];
    final ids = byId.keys.toList()..sort();
    for (final id in ids) {
      final group = byId[id]!;
      final wavs = group.where((entry) => entry.isWav).toList();
      if (wavs.isEmpty) continue;
      if (isClaimed != null && isClaimed(id)) {
        // The device-side delete for this id is unresolved; the exact local
        // copy may still be needed as its proof.
        for (final wav in wavs) {
          skips.add(
            WavCleanupSkip(
              fileId: id,
              path: wav.path,
              reason: WavCleanupSkipReason.deviceDeleteClaimed,
            ),
          );
        }
        continue;
      }
      final opuses = group.where((entry) => entry.isOpus).toList();

      WavCleanupSkipReason? groupReason;
      if (wavs.length > 1) {
        groupReason = WavCleanupSkipReason.duplicateWav;
      } else if (opuses.isEmpty) {
        groupReason = WavCleanupSkipReason.missingOpus;
      } else if (opuses.length > 1) {
        groupReason = WavCleanupSkipReason.duplicateOpus;
      }
      if (groupReason != null) {
        for (final wav in wavs) {
          skips.add(
            WavCleanupSkip(fileId: id, path: wav.path, reason: groupReason),
          );
        }
        continue;
      }

      final wav = wavs.single;
      final opus = opuses.single;
      WavCleanupSkipReason? reason;
      if (catalogPaths[id] != wav.path) {
        reason = WavCleanupSkipReason.notCatalogPath;
      } else if (opus.bytes <= 0) {
        reason = WavCleanupSkipReason.opusEmpty;
      } else if (opus.bytes % frameSize != 0) {
        reason = WavCleanupSkipReason.opusNotFrameAligned;
      } else if (opus.modified.isAfter(wav.modified)) {
        reason = WavCleanupSkipReason.opusNewerThanWav;
      } else if (wav.bytes < wavHeaderBytes) {
        reason = WavCleanupSkipReason.wavTooSmall;
      } else if (wav.bytes != expectedWavBytes(opus.bytes)) {
        reason = WavCleanupSkipReason.sizeMismatch;
      } else if (isLocked(id, wav.path, opus.path)) {
        reason = WavCleanupSkipReason.recordingLocked;
      } else if (isPlaying(id, wav.path) || isPlaying(id, opus.path)) {
        reason = WavCleanupSkipReason.playing;
      }
      if (reason != null) {
        skips.add(WavCleanupSkip(fileId: id, path: wav.path, reason: reason));
        continue;
      }

      final proof = await readProof(wav, opus);
      if (proof.proof == null) {
        skips.add(
          WavCleanupSkip(
            fileId: id,
            path: wav.path,
            reason: proof.reason ?? WavCleanupSkipReason.unreadable,
          ),
        );
        continue;
      }
      candidates.add(
        WavCleanupCandidate(
          fileId: id,
          wavPath: wav.path,
          opusPath: opus.path,
          label: ExportCatalog.editableLabelFromPath(wav.path),
          proof: proof.proof!,
        ),
      );
    }

    return WavCleanupPlan(
      candidates: candidates,
      skips: skips,
      wavCount: wavCount,
      wavBytes: wavBytes,
      opusCount: opusStats.count,
      opusBytes: opusStats.bytes,
      incompleteCount: incompleteStats.count,
      incompleteBytes: incompleteStats.bytes,
      partialWavCount: partialWavStats.count,
      partialWavBytes: partialWavStats.bytes,
      rawOpusCount: rawOpusStats.count,
      rawOpusBytes: rawOpusStats.bytes,
      stalePartialCount: stalePartialStats.count,
      stalePartialBytes: stalePartialStats.bytes,
    );
  }

  /// Convenience entry point used by the controller: list once, then evaluate.
  static Future<WavCleanupPlan> scan({
    required Directory exportsDirectory,
    required Map<int, String> catalogPaths,
    required String? blockedReason,
    required bool Function(int fileId, String wavPath, String opusPath)
    isLocked,
    required bool Function(int fileId, String path) isPlaying,
    bool Function(int fileId)? isClaimed,
    required DateTime now,
  }) async {
    final listed = await entries(exportsDirectory);
    return evaluate(
      entries: listed,
      catalogPaths: catalogPaths,
      blockedReason: blockedReason,
      isLocked: isLocked,
      isPlaying: isPlaying,
      isClaimed: isClaimed,
      now: now,
    );
  }

  /// Minimum idle age before a `.part`/`.incomplete` leftover may be removed.
  ///
  /// A conversion or pull writes its `.part` continuously; ten minutes of no
  /// mtime change is far beyond any live writer's gap, and the synchronous
  /// controller gate re-checks the live registry immediately before unlink.
  static const Duration stalePartialMinimumAge = Duration(minutes: 10);

  /// The complete names the app itself writes for transient leftovers.
  ///
  /// `<id>.wav.part[.n]` / `<id>.opus.part[.n]` come from [OpusWave] / the BLE
  /// pull (numbered names are the exclusive attempt temps a later attempt takes
  /// while an older `.part` is still on disk); `<id>_<label>.wav.part[.n]` is
  /// the same conversion after a user rename. The whole name is anchored on
  /// purpose: [ExportCatalog.fileIdFromPath] only reads a leading digit run, so
  /// `123abc.wav.part` would otherwise resolve to id 123 and be deleted even
  /// though the app never writes that name.
  static final RegExp _deletablePartialName = RegExp(
    r'^\d+(?:_[^/\\]*)?\.(?:wav|opus)\.part(?:\.\d+)?$',
  );

  /// Whether [entry] is a leftover this cleanup may delete.
  ///
  /// Only the two transient suffixes with a complete app-written name are
  /// eligible: `.wav.part[.n]` (an `OpusWave` conversion that died before its
  /// rename) and `.opus.part[.n]` (a pull/recording slice or attempt temp).
  /// `.opus.incomplete` is counted but deliberately kept: for a suspicious take
  /// it may be the only local diagnostic copy. A stray name that does not match
  /// the app's own `<id>[_<label>].<wav|opus>.part[.n]` shape is never an
  /// app-written leftover and is kept as well.
  static bool isDeletablePartial(WavCleanupEntry entry) =>
      (entry.kind == WavCleanupEntryKind.partialWav ||
          entry.kind == WavCleanupEntryKind.incompleteOpus) &&
      _deletablePartialName.hasMatch(entry.name);

  /// Stale, deletable partial files from one already-completed [entries]
  /// listing.
  ///
  /// [isBusy] lets the caller exclude ids owned by a live conversion/pull;
  /// the controller still re-checks that predicate synchronously right before
  /// each unlink. [now] is injectable so the age rule is testable.
  static List<WavCleanupEntry> stalePartialEntries(
    Iterable<WavCleanupEntry> entries, {
    required DateTime now,
    Duration minimumAge = stalePartialMinimumAge,
    bool Function(WavCleanupEntry entry)? isBusy,
  }) {
    final cutoff = now.subtract(minimumAge);
    return [
      for (final entry in entries)
        if (isDeletablePartial(entry) &&
            !entry.modified.isAfter(cutoff) &&
            !(isBusy?.call(entry) ?? false))
          entry,
    ];
  }

  /// Re-proves [candidate] against the filesystem right now.
  ///
  /// The current fingerprint must equal the one from the dry-run; a same-sized
  /// but different Opus is not the file the WAV was derived from.
  static Future<WavCleanupCheck> verifyCandidate(
    WavCleanupCandidate candidate,
  ) async {
    try {
      final wavFile = File(candidate.wavPath);
      final opusFile = File(candidate.opusPath);
      final wavStat = await wavFile.stat();
      final opusStat = await opusFile.stat();
      if (wavStat.type != FileSystemEntityType.file ||
          opusStat.type != FileSystemEntityType.file) {
        return _fail(candidate, WavCleanupSkipReason.unreadable);
      }
      if (wavStat.size != candidate.proof.wavBytes ||
          opusStat.size != candidate.proof.opusBytes ||
          wavStat.modified != candidate.proof.wavModified ||
          opusStat.modified != candidate.proof.opusModified) {
        return _fail(candidate, WavCleanupSkipReason.changedWhileChecking);
      }
      final wav = WavCleanupEntry(
        path: candidate.wavPath,
        name: p.basename(candidate.wavPath),
        fileId: candidate.fileId,
        kind: WavCleanupEntryKind.wav,
        bytes: wavStat.size,
        modified: wavStat.modified,
      );
      final opus = WavCleanupEntry(
        path: candidate.opusPath,
        name: p.basename(candidate.opusPath),
        fileId: candidate.fileId,
        kind: WavCleanupEntryKind.opus,
        bytes: opusStat.size,
        modified: opusStat.modified,
      );
      final proof = await readProof(wav, opus);
      if (proof.proof == null) {
        return WavCleanupCheck.fail(
          WavCleanupSkip(
            fileId: candidate.fileId,
            path: candidate.wavPath,
            reason: proof.reason ?? WavCleanupSkipReason.unreadable,
          ),
        );
      }
      final fresh = proof.proof!;
      if (!fresh.fingerprint.matches(candidate.proof.fingerprint)) {
        return _fail(candidate, WavCleanupSkipReason.changedWhileChecking);
      }
      return WavCleanupCheck.pass(
        WavCleanupCandidate(
          fileId: candidate.fileId,
          wavPath: candidate.wavPath,
          opusPath: candidate.opusPath,
          label: candidate.label,
          proof: fresh,
        ),
      );
    } catch (_) {
      return _fail(candidate, WavCleanupSkipReason.unreadable);
    }
  }

  /// `44 + frames * 1920`, the exact size [OpusWave] writes for [opusBytes].
  static int expectedWavBytes(int opusBytes) {
    if (opusBytes <= 0 || opusBytes % frameSize != 0) return -1;
    return wavHeaderBytes + (opusBytes ~/ frameSize) * pcmBytesPerFrame;
  }

  /// Reads the head/tail fingerprint of a raw Opus payload.
  ///
  /// Returns null for files shorter than the 64-byte probe or on I/O errors.
  static Future<WavCleanupOpusFingerprint?> readOpusFingerprint(
    File file, {
    int? expectedBytes,
  }) async {
    try {
      final length = expectedBytes ?? await file.length();
      if (length < 64) return null;
      final input = await file.open();
      try {
        final head = await _readExactly(input, 64);
        await input.setPosition(length - 64);
        final tail = await _readExactly(input, 64);
        if (head.length != 64 || tail.length != 64) return null;
        return WavCleanupOpusFingerprint(bytes: length, head: head, tail: tail);
      } finally {
        await input.close();
      }
    } catch (_) {
      return null;
    }
  }

  /// Proven header + Opus fingerprint, or the failing reason.
  static Future<({WavCleanupProof? proof, WavCleanupSkipReason? reason})>
  readProof(WavCleanupEntry wav, WavCleanupEntry opus) async {
    try {
      final wavFile = File(wav.path);
      final opusFile = File(opus.path);
      final opusBefore = await opusFile.stat();
      final wavBefore = await wavFile.stat();
      if (opusBefore.size != opus.bytes ||
          wavBefore.size != wav.bytes ||
          opusBefore.modified != opus.modified ||
          wavBefore.modified != wav.modified) {
        return (proof: null, reason: WavCleanupSkipReason.changedWhileChecking);
      }
      final fingerprint = await readOpusFingerprint(
        opusFile,
        expectedBytes: opusBefore.size,
      );
      if (fingerprint == null) {
        return (proof: null, reason: WavCleanupSkipReason.unreadable);
      }
      if (OggOpus.isOgg(fingerprint.head)) {
        return (proof: null, reason: WavCleanupSkipReason.opusIsOgg);
      }
      final header = await _readWavHeader(wavFile);
      if (header == null ||
          !matchesWavHeader(
            header: header,
            wavBytes: wavBefore.size,
            opusBytes: fingerprint.bytes,
          )) {
        return (proof: null, reason: WavCleanupSkipReason.wavHeaderMismatch);
      }
      // Another writer may have replaced either file while the probes ran.
      final opusAfter = await opusFile.stat();
      final wavAfter = await wavFile.stat();
      if (opusAfter.size != opusBefore.size ||
          wavAfter.size != wavBefore.size ||
          opusAfter.modified != opusBefore.modified ||
          wavAfter.modified != wavBefore.modified) {
        return (proof: null, reason: WavCleanupSkipReason.changedWhileChecking);
      }
      return (
        proof: WavCleanupProof(
          fingerprint: fingerprint,
          wavBytes: wavBefore.size,
          opusModified: opusBefore.modified,
          wavModified: wavBefore.modified,
        ),
        reason: null,
      );
    } catch (_) {
      return (proof: null, reason: WavCleanupSkipReason.unreadable);
    }
  }

  /// Exact 44-byte header check for the WAV that [OpusWave] writes.
  static bool matchesWavHeader({
    required Uint8List header,
    required int wavBytes,
    required int opusBytes,
  }) {
    if (header.length != wavHeaderBytes ||
        wavBytes <= wavHeaderBytes ||
        opusBytes <= 0 ||
        opusBytes % frameSize != 0) {
      return false;
    }
    final pcmBytes = (opusBytes ~/ frameSize) * pcmBytesPerFrame;
    if (wavBytes != pcmBytes + wavHeaderBytes) return false;
    final data = ByteData.sublistView(header);
    if (!_ascii(header, 0, 'RIFF') || !_ascii(header, 8, 'WAVE')) {
      return false;
    }
    if (data.getUint32(4, Endian.little) != 36 + pcmBytes) return false;
    if (!_ascii(header, 12, 'fmt ')) return false;
    if (data.getUint32(16, Endian.little) != 16) return false;
    if (data.getUint16(20, Endian.little) != 1) return false; // PCM
    if (data.getUint16(22, Endian.little) != 1) return false; // mono
    if (data.getUint32(24, Endian.little) != 48000) return false;
    if (data.getUint32(28, Endian.little) != 96000) return false;
    if (data.getUint16(32, Endian.little) != 2) return false;
    if (data.getUint16(34, Endian.little) != 16) return false;
    if (!_ascii(header, 36, 'data')) return false;
    return data.getUint32(40, Endian.little) == pcmBytes;
  }

  static bool sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Future<Uint8List?> _readWavHeader(File file) async {
    try {
      final input = await file.open();
      try {
        final header = await _readExactly(input, wavHeaderBytes);
        return header.length == wavHeaderBytes ? header : null;
      } finally {
        await input.close();
      }
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List> _readExactly(
    RandomAccessFile file,
    int length,
  ) async {
    final builder = BytesBuilder(copy: false);
    while (builder.length < length) {
      final chunk = await file.read(length - builder.length);
      if (chunk.isEmpty) break;
      builder.add(chunk);
    }
    return builder.toBytes();
  }

  static WavCleanupCheck _fail(
    WavCleanupCandidate candidate,
    WavCleanupSkipReason reason,
  ) => WavCleanupCheck.fail(
    WavCleanupSkip(
      fileId: candidate.fileId,
      path: candidate.wavPath,
      reason: reason,
    ),
  );

  static bool _ascii(List<int> bytes, int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      if (bytes[offset + i] != value.codeUnitAt(i)) return false;
    }
    return true;
  }
}
