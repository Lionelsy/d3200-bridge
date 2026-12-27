import 'dart:io';
import 'dart:typed_data';

/// Identity of one local file at the moment it was verified.
///
/// A path plus a length cannot tell the verified file from a different file of
/// the same length that later occupies the path (another take, a repaired
/// export, a re-download), and a file can vanish or be truncated at any point
/// between a check and the action it authorised. This captures what the file
/// system and a few evenly spread content windows say about the file, and
/// re-captures exactly that later.
///
/// Fail closed by construction: anything unusual — a missing file, a symbolic
/// link, a directory, a different length, a read or `stat` error, a file that
/// changed while it was being read — makes [capture] return `null` and
/// [stillMatches] return `false`.
///
/// Both operations are synchronous and cheap (one open, at most
/// [windowCount] short reads and a handful of `stat` calls), so they are safe
/// to run inside a guard that must not yield.
class LocalFileFingerprint {
  const LocalFileFingerprint._({
    required this.length,
    required this._modifiedUs,
    required this._changedUs,
    required this._windows,
  });

  /// Content windows sampled across a file larger than [windowCount] ×
  /// [windowBytes], first and last included.
  static const int windowCount = 16;

  /// Bytes read per window.
  static const int windowBytes = 1024;

  /// Length the file had when it was captured.
  final int length;

  /// Last data modification, and last inode change, in microseconds since the
  /// epoch. Together they also catch a file replaced by one of another size
  /// restored to this length, or rewritten with the same bytes.
  final int _modifiedUs;
  final int _changedUs;

  /// The sampled bytes in file order. A file no larger than
  /// [windowCount] × [windowBytes] is sampled whole, in one window.
  final List<Uint8List> _windows;

  /// Captures the regular file at [path], which must be exactly
  /// [expectedLength] bytes long.
  static LocalFileFingerprint? capture(
    String path, {
    required int expectedLength,
  }) {
    if (expectedLength <= 0) return null;
    try {
      // A symbolic link is never the verified file, even when it points at a
      // byte-identical one.
      if (!_isRegularFilePath(path)) return null;
      final handle = File(path).openSync();
      try {
        final before = FileStat.statSync(path);
        if (!_isRegularFile(before) ||
            before.size != expectedLength ||
            handle.lengthSync() != expectedLength) {
          return null;
        }
        final windows = _readWindows(handle, expectedLength);
        if (windows == null) return null;
        // The path must still name the file that was opened, and that file
        // must not have changed while it was read.
        final after = FileStat.statSync(path);
        if (!_sameFile(before, after) || !_isRegularFilePath(path)) {
          return null;
        }
        return LocalFileFingerprint._(
          length: expectedLength,
          modifiedUs: before.modified.microsecondsSinceEpoch,
          changedUs: before.changed.microsecondsSinceEpoch,
          windows: windows,
        );
      } finally {
        handle.closeSync();
      }
    } catch (_) {
      // Missing, unreadable, or gone between calls: not the verified file.
      return null;
    }
  }

  /// Last data modification, in microseconds since the epoch.
  int get modifiedUs => _modifiedUs;

  /// Last inode change, in microseconds since the epoch.
  int get changedUs => _changedUs;

  /// 32 lowercase hex over the length and the sampled content windows.
  ///
  /// Deterministic for the captured content, so an unchanged file keeps the
  /// same digest across captures while a rewritten file of the same length
  /// changes it.
  String get sampleDigest {
    var a = 0x811c9dc5;
    var b = 0x9e3779b9;
    var c = 0x85ebca6b;
    var d = 0xc2b2ae35;
    void mixByte(int byte) {
      a = ((a ^ byte) * 0x01000193) & 0xFFFFFFFF;
      b = ((b + byte + 0x7F4A7C15) * 0x01000193) & 0xFFFFFFFF;
      c = ((c ^ (byte + 0x51ED270B)) * 0x5BD1E995) & 0xFFFFFFFF;
      d = ((d + (byte ^ 0x27D4EB2F)) * 0x01000193) & 0xFFFFFFFF;
    }

    var remaining = length;
    for (var i = 0; i < 8; i++) {
      mixByte(remaining & 0xFF);
      remaining >>= 8;
    }
    for (final window in _windows) {
      mixByte(window.length & 0xFF);
      for (final byte in window) {
        mixByte(byte);
      }
    }
    String hex(int value) => value.toRadixString(16).padLeft(8, '0');
    return '${hex(a)}${hex(b)}${hex(c)}${hex(d)}';
  }

  /// Whether the file at [path] is still exactly the captured one.
  bool stillMatches(String path) {
    final now = capture(path, expectedLength: length);
    if (now == null) return false;
    if (now._modifiedUs != _modifiedUs || now._changedUs != _changedUs) {
      return false;
    }
    if (now._windows.length != _windows.length) return false;
    for (var i = 0; i < _windows.length; i++) {
      if (!_sameBytes(now._windows[i], _windows[i])) return false;
    }
    return true;
  }

  /// The path itself must be a regular file, not a link to one.
  static bool _isRegularFilePath(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.file;

  static bool _isRegularFile(FileStat stat) =>
      stat.type == FileSystemEntityType.file;

  /// Whether two `stat` results describe the same unchanged file.
  static bool _sameFile(FileStat a, FileStat b) =>
      a.type == b.type &&
      a.size == b.size &&
      a.modified == b.modified &&
      a.changed == b.changed;

  static List<Uint8List>? _readWindows(RandomAccessFile handle, int length) {
    try {
      if (length <= windowCount * windowBytes) {
        return <Uint8List>[handle.readSync(length)];
      }
      final windows = <Uint8List>[];
      final lastWindowStart = length - windowBytes;
      for (var i = 0; i < windowCount; i++) {
        final offset = (i * lastWindowStart) ~/ (windowCount - 1);
        handle.setPositionSync(offset);
        final window = handle.readSync(windowBytes);
        if (window.length != windowBytes) return null;
        windows.add(window);
      }
      return windows;
    } catch (_) {
      return null;
    }
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
