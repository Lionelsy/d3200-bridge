part of '../realtime_stream.dart';

/// Local, per-file AES-CTR material used to resume a realtime transfer after
/// pause or an app relaunch. This is local-only data for the user's own
/// recordings; it is never sent anywhere.
///
/// [write]/[remove] are serialized through one internal queue: their
/// read-modify-write cycles must not interleave, or one call overwrites the
/// other's entry. The table itself lands atomically (temp file + fsync +
/// rename), so a crash mid-write leaves the previous table intact. [read]
/// deliberately stays lock-free: seeing a slightly stale table only means a
/// key is not restored and slices keep dropping (fail-closed, no noise), it
/// can never corrupt anything.
class RealtimeFileKeyStore {
  File? _file;
  File? _encryptedMarkerFile;

  /// Tail of the serialized write/remove chain. Failures are absorbed by
  /// [_enqueue] so one broken operation cannot poison the ones behind it.
  Future<void> _queue = Future<void>.value();

  Future<File> _path() async {
    final cached = _file;
    if (cached != null) return cached;
    return _file = await AppPaths.supportFile('realtime_file_keys.json');
  }

  Future<File> _encryptedPath() async {
    final cached = _encryptedMarkerFile;
    if (cached != null) return cached;
    return _encryptedMarkerFile = await AppPaths.supportFile(
      'realtime_encrypted_files.json',
    );
  }

  /// Runs [task] after every previously queued store operation completed.
  Future<void> _enqueue(Future<void> Function() task) {
    final result = _queue.then((_) => task());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Atomically replaces a JSON file: write a temp file with fsync, then rename
  /// it over [file]. On failure the temp file is removed and the previous file
  /// survives untouched.
  Future<void> _writeJsonAtomically(File file, Object payload) async {
    final tmp = File('${file.path}.tmp');
    try {
      await tmp.writeAsString(jsonEncode(payload), flush: true);
      await tmp.rename(file.path);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {
        // A leftover temp file is inert; never mask the original error.
      }
      rethrow;
    }
  }

  Future<void> _writeAll(Map<String, dynamic> all) async {
    final file = await _path();
    await _writeJsonAtomically(file, all);
  }

  Future<FileDecryptMaterial?> read(String fileId) async {
    try {
      final file = await _path();
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final entry = decoded[fileId];
      if (entry is! Map) return null;
      final key = _hexToBytes(entry['key']);
      final nonce = _hexToBytes(entry['nonce']);
      if (key == null || nonce == null) return null;
      return FileDecryptMaterial(key: key, nonce: nonce);
    } catch (e) {
      stderr.writeln('[Realtime] file key read failed: $e');
      return null;
    }
  }

  /// Records that [fileId] has used encryption so a resumed session whose key
  /// was evicted, deleted, or failed to persist still fails closed instead of
  /// falling back to the plaintext `0xbc` heuristic.
  Future<void> markEncrypted(String fileId) {
    return _enqueue(() async {
      try {
        final file = await _encryptedPath();
        final ids = <String>[];
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is List) {
            for (final item in decoded) {
              if (item is String && item.isNotEmpty) ids.add(item);
            }
          }
        }
        ids.remove(fileId);
        ids.add(fileId);
        if (ids.length > 64) {
          ids.removeRange(0, ids.length - 64);
        }
        await _writeJsonAtomically(file, ids);
      } catch (e) {
        stderr.writeln('[Realtime] encrypted marker write failed: $e');
      }
    });
  }

  /// Removes [fileId] from the persisted encrypted-file marker set (used when
  /// a fresh take starts on a reused id).
  Future<void> clearEncrypted(String fileId) {
    return _enqueue(() async {
      try {
        final file = await _encryptedPath();
        if (!await file.exists()) return;
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! List) return;
        final ids = <String>[
          for (final item in decoded)
            if (item is String && item.isNotEmpty && item != fileId) item,
        ];
        if (ids.length == decoded.length) return;
        await _writeJsonAtomically(file, ids);
      } catch (e) {
        stderr.writeln('[Realtime] encrypted marker clear failed: $e');
      }
    });
  }

  /// True when on-disk metadata indicates [fileId] previously used encryption
  /// (either listed in `realtime_encrypted_files.json`, present in
  /// `realtime_file_keys.json` with unreadable material, or the key table
  /// itself is unreadable/corrupt).
  Future<bool> isKnownEncrypted(String fileId) async {
    try {
      final markerFile = await _encryptedPath();
      if (await markerFile.exists()) {
        final decoded = jsonDecode(await markerFile.readAsString());
        if (decoded is List && decoded.contains(fileId)) return true;
        if (decoded is! List) return true;
      }
    } catch (_) {
      return true;
    }
    try {
      final keysFile = await _path();
      if (!await keysFile.exists()) return false;
      final decoded = jsonDecode(await keysFile.readAsString());
      if (decoded is! Map) return true;
      return decoded.containsKey(fileId);
    } catch (_) {
      return true;
    }
  }

  Future<void> write(String fileId, FileDecryptMaterial material) {
    return _enqueue(() async {
      try {
        final file = await _path();
        Map<String, dynamic> all = <String, dynamic>{};
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map) {
            all = decoded.map((k, v) => MapEntry('$k', v));
          }
        }
        all[fileId] = <String, dynamic>{
          'key': _bytesToHex(material.key),
          'nonce': _bytesToHex(material.nonce),
          'savedAt': DateTime.now().toIso8601String(),
        };
        if (all.length > 16) {
          final entries = all.entries.toList()
            ..sort((a, b) {
              final av = a.value is Map ? '${a.value['savedAt']}' : '';
              final bv = b.value is Map ? '${b.value['savedAt']}' : '';
              return av.compareTo(bv);
            });
          for (final e in entries.take(all.length - 16)) {
            all.remove(e.key);
          }
        }
        await _writeAll(all);
      } catch (e) {
        // Never throw: the key write is fire-and-forget for the head path and
        // awaited by the pause finalize. The old table survives; a resume
        // without the key keeps dropping slices (fail-closed) instead of
        // decrypting them into noise.
        stderr.writeln('[Realtime] file key write failed: $e');
      }
    });
  }

  /// Forgets a file's persisted key material.
  ///
  /// A fresh take preserves the old material next to its quarantined export
  /// and then removes the live entry: a later plaintext resume of the new take
  /// must never restore the previous take's key.
  Future<void> remove(String fileId) {
    return _enqueue(() async {
      try {
        final file = await _path();
        if (!await file.exists()) return;
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map || !decoded.containsKey(fileId)) return;
        decoded.remove(fileId);
        await _writeAll(decoded.map((k, v) => MapEntry('$k', v)));
      } catch (e) {
        // Same contract as [write]: absorb the failure, keep the old table.
        stderr.writeln('[Realtime] file key remove failed: $e');
      }
    });
  }
}

String _bytesToHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List? _hexToBytes(Object? value) {
  if (value is! String || value.isEmpty || value.length.isOdd) return null;
  final out = Uint8List(value.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final b = int.tryParse(value.substring(i * 2, i * 2 + 2), radix: 16);
    if (b == null) return null;
    out[i] = b;
  }
  return out;
}
