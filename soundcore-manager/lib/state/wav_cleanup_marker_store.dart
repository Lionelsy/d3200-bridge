import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'wav_cleanup.dart';

/// Proof persisted after the app deleted a derived WAV.
///
/// It records the raw Opus bytes the WAV was derived from. A later local
/// library scan compares the live Opus fingerprint before re-applying the
/// deleted WAV's label; it no longer skips or triggers `.opus → .wav`
/// conversion, because catalogue loading performs no pre-generation.
class WavCleanupMarker {
  const WavCleanupMarker({
    required this.fileId,
    required this.fingerprint,
    required this.wavLabel,
  });

  final int fileId;
  final WavCleanupOpusFingerprint fingerprint;

  /// Label of the deleted WAV, or empty when it had none.
  final String wavLabel;

  bool matches(WavCleanupOpusFingerprint candidate) =>
      fingerprint.matches(candidate);
}

/// Per-file marker under `exports/.wav-cleanup/<id>.json`.
///
/// One JSON document per recording keeps a corrupt marker scoped to that id:
/// it only loses that id's restored label, never a wrong deletion. Writes go
/// to `<id>.json.tmp` and are renamed into place.
class WavCleanupMarkerStore {
  WavCleanupMarkerStore(this.exportsDirectory);

  static const int version = 1;
  static const String directoryName = '.wav-cleanup';

  final Directory exportsDirectory;

  Directory get _directory =>
      Directory(p.join(exportsDirectory.path, directoryName));

  File fileFor(int fileId) => File(p.join(_directory.path, '$fileId.json'));

  Future<WavCleanupMarker?> read(int fileId) async {
    final file = fileFor(fileId);
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['version'] != version) return null;
      if (decoded['fileId'] != fileId) return null;
      final opusBytes = decoded['opusBytes'];
      final head = decoded['opusHead'];
      final tail = decoded['opusTail'];
      final label = decoded['label'];
      if (opusBytes is! int || opusBytes <= 0) return null;
      if (head is! String || tail is! String || label is! String) return null;
      final headBytes = base64Decode(head);
      final tailBytes = base64Decode(tail);
      if (headBytes.length != 64 || tailBytes.length != 64) return null;
      return WavCleanupMarker(
        fileId: fileId,
        fingerprint: WavCleanupOpusFingerprint(
          bytes: opusBytes,
          head: Uint8List.fromList(headBytes),
          tail: Uint8List.fromList(tailBytes),
        ),
        wavLabel: label,
      );
    } catch (_) {
      return null;
    }
  }

  Future<bool> matches(
    int fileId,
    WavCleanupOpusFingerprint fingerprint,
  ) async {
    final marker = await read(fileId);
    return marker != null && marker.matches(fingerprint);
  }

  /// Atomically writes [marker]. Returns false on any I/O or encoding error,
  /// in which case the controller keeps the WAV.
  Future<bool> write(WavCleanupMarker marker) async {
    final file = fileFor(marker.fileId);
    final temporary = File('${file.path}.tmp');
    try {
      await _directory.create(recursive: true);
      final json = <String, dynamic>{
        'version': version,
        'fileId': marker.fileId,
        'opusBytes': marker.fingerprint.bytes,
        'opusHead': base64Encode(marker.fingerprint.head),
        'opusTail': base64Encode(marker.fingerprint.tail),
        'label': marker.wavLabel,
      };
      await temporary.writeAsString(jsonEncode(json), flush: true);
      await temporary.rename(file.path);
      return true;
    } catch (_) {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {}
      return false;
    }
  }

  /// Test-only gate awaited in [remove] before it touches the file system.
  ///
  /// Tests hold a reused-file marker removal open to prove that a new take's
  /// final cannot be erased while the old take's disk cleanup is pending. It
  /// must stay `null` in production; `kDebugMode` makes it inert otherwise.
  @visibleForTesting
  static Future<void> Function()? debugRemoveGate;

  /// Best-effort removal for local delete / take reuse. Missing files are fine.
  Future<void> remove(int fileId) async {
    if (kDebugMode) {
      final gate = debugRemoveGate;
      if (gate != null) await gate();
    }
    final file = fileFor(fileId);
    final temporary = File('${file.path}.tmp');
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
    try {
      if (await temporary.exists()) await temporary.delete();
    } catch (_) {}
  }
}
