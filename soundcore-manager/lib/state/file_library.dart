import '../protocol/models.dart';
import 'export_catalog.dart';

/// How the recording library orders one tab's list.
enum RecordingSort { newest, oldest, name, duration }

/// Pure filtering/ordering helpers for the recording library tabs.
///
/// An empty query only skips filtering — sorting still applies.
class FileLibrary {
  FileLibrary._();

  /// Local exports matching [query] (title, path or transcript text), ordered
  /// by [sort]. Unparsable file ids and unknown durations always go last.
  ///
  /// [displayTextForPath] lets the caller add the text the row actually shows
  /// (a date title for unnamed recordings, or the alias-resolved transcript).
  /// Searching only the stored label/transcript would hide rows whose visible
  /// title or preview matches the query.
  static List<String> localPaths({
    required Iterable<String> paths,
    required String query,
    required Map<String, String> transcriptsByPath,
    required RecordingSort sort,
    Duration? Function(String path)? durationForPath,
    String? Function(String path)? displayTextForPath,
  }) {
    final needle = query.trim().toLowerCase();
    final filtered = paths.where((path) {
      if (needle.isEmpty) return true;
      if (path.toLowerCase().contains(needle)) return true;
      if (ExportCatalog.editableLabelFromPath(
        path,
      ).toLowerCase().contains(needle)) {
        return true;
      }
      final transcript = transcriptsByPath[path];
      if (transcript != null && transcript.toLowerCase().contains(needle)) {
        return true;
      }
      final displayed = displayTextForPath?.call(path);
      return displayed != null && displayed.toLowerCase().contains(needle);
    }).toList();
    filtered.sort((a, b) => _compareLocal(a, b, sort, durationForPath));
    return filtered;
  }

  /// Device inventory matching [query] (title, file id or size label), ordered
  /// by [sort]. Unknown durations go last.
  static List<OfflineFileEntry> deviceFiles({
    required Iterable<OfflineFileEntry> files,
    required String query,
    required RecordingSort sort,
  }) {
    final needle = query.trim().toLowerCase();
    final filtered = files.where((file) {
      if (needle.isEmpty) return true;
      if (file.title.toLowerCase().contains(needle)) return true;
      if ('${file.fileId}'.contains(needle)) return true;
      return file.sizeLabel.toLowerCase().contains(needle);
    }).toList();
    filtered.sort((a, b) => _compareDevice(a, b, sort));
    return filtered;
  }

  /// Whether [paths] already follows the default newest-first order.
  ///
  /// `RecorderController.exportedPaths` is maintained by
  /// `ExportCatalog.newestPathsFirst`, so the local list can render it without
  /// another filter/sort pass. Reusing [_compareLocal] keeps this check in
  /// lockstep with [localPaths]; an unsorted list (for example a test fixture
  /// seeded by hand) still takes the normal sort path.
  static bool isNewestOrdered(Iterable<String> paths) {
    String? previous;
    for (final path in paths) {
      if (previous != null &&
          _compareLocal(previous, path, RecordingSort.newest, null) > 0) {
        return false;
      }
      previous = path;
    }
    return true;
  }

  static int _compareLocal(
    String a,
    String b,
    RecordingSort sort,
    Duration? Function(String path)? durationForPath,
  ) {
    switch (sort) {
      case RecordingSort.newest:
      case RecordingSort.oldest:
        final idA = ExportCatalog.fileIdFromPath(a);
        final idB = ExportCatalog.fileIdFromPath(b);
        if (idA != null && idB != null && idA != idB) {
          return sort == RecordingSort.newest
              ? idB.compareTo(idA)
              : idA.compareTo(idB);
        }
        if (idA != null && idB == null) return -1;
        if (idA == null && idB != null) return 1;
        return _tieBreak(a, b, _labelCompare);
      case RecordingSort.name:
        return _tieBreak(a, b, _labelCompare);
      case RecordingSort.duration:
        final durationA = _knownDuration(durationForPath?.call(a));
        final durationB = _knownDuration(durationForPath?.call(b));
        if (durationA != null && durationB != null && durationA != durationB) {
          return durationB.compareTo(durationA);
        }
        if (durationA != null && durationB == null) return -1;
        if (durationA == null && durationB != null) return 1;
        return _tieBreak(a, b, _labelCompare);
    }
  }

  static int _compareDevice(
    OfflineFileEntry a,
    OfflineFileEntry b,
    RecordingSort sort,
  ) {
    switch (sort) {
      case RecordingSort.newest:
        return b.fileId.compareTo(a.fileId);
      case RecordingSort.oldest:
        return a.fileId.compareTo(b.fileId);
      case RecordingSort.name:
        final byName = _naturalCompare(a.title, b.title);
        return byName != 0 ? byName : a.fileId.compareTo(b.fileId);
      case RecordingSort.duration:
        final durationA = _knownDuration(
          a.durationMs > 0 ? Duration(milliseconds: a.durationMs) : null,
        );
        final durationB = _knownDuration(
          b.durationMs > 0 ? Duration(milliseconds: b.durationMs) : null,
        );
        if (durationA != null && durationB != null && durationA != durationB) {
          return durationB.compareTo(durationA);
        }
        if (durationA != null && durationB == null) return -1;
        if (durationA == null && durationB != null) return 1;
        return b.fileId.compareTo(a.fileId);
    }
  }

  static int _labelCompare(String a, String b) => _naturalCompare(
    ExportCatalog.editableLabelFromPath(a),
    ExportCatalog.editableLabelFromPath(b),
  );

  /// Sort is not stable in Dart, so every comparison falls back to the raw
  /// path/id to keep repeated renders identical.
  static int _tieBreak(
    String a,
    String b,
    int Function(String, String) primary,
  ) {
    final result = primary(a, b);
    return result != 0 ? result : a.compareTo(b);
  }

  static Duration? _knownDuration(Duration? value) =>
      value == null || value <= Duration.zero ? null : value;

  static bool _isDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;

  /// Case-insensitive comparison that keeps digit runs in numeric order, so
  /// "第 2 段" sorts before "第 10 段".
  static int _naturalCompare(String a, String b) {
    final left = a.toLowerCase();
    final right = b.toLowerCase();
    var i = 0;
    var j = 0;
    while (i < left.length && j < right.length) {
      final digitLeft = _isDigit(left.codeUnitAt(i));
      final digitRight = _isDigit(right.codeUnitAt(j));
      if (digitLeft && digitRight) {
        final startLeft = i;
        final startRight = j;
        while (i < left.length && _isDigit(left.codeUnitAt(i))) {
          i++;
        }
        while (j < right.length && _isDigit(right.codeUnitAt(j))) {
          j++;
        }
        final digitsLeft = _stripLeadingZeros(left.substring(startLeft, i));
        final digitsRight = _stripLeadingZeros(right.substring(startRight, j));
        if (digitsLeft.length != digitsRight.length) {
          return digitsLeft.length - digitsRight.length;
        }
        final byDigits = digitsLeft.compareTo(digitsRight);
        if (byDigits != 0) return byDigits;
        continue;
      }
      final charLeft = left.codeUnitAt(i);
      final charRight = right.codeUnitAt(j);
      if (charLeft != charRight) return charLeft - charRight;
      i++;
      j++;
    }
    final remaining = (left.length - i) - (right.length - j);
    if (remaining != 0) return remaining;
    return a.compareTo(b);
  }

  static String _stripLeadingZeros(String digits) {
    var start = 0;
    while (start < digits.length && digits.codeUnitAt(start) == 0x30) {
      start++;
    }
    return digits.substring(start);
  }
}
