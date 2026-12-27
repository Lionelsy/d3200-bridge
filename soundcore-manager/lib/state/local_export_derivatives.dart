import 'export_catalog.dart';

/// Filename rules for the files the app itself may create beside a local
/// export.
///
/// Explicit delete/rename uses this to find every artifact of one recording
/// id without walking subdirectories (`.quarantine/`, `.wav-cleanup/`) and
/// without treating an unrelated id — or a name such as `123abc.wav` — as
/// belonging to `123`. `ExportCatalog` remains the single id parser; this
/// class only adds the stem boundary and the App-written suffix allow-list.
class LocalExportDerivatives {
  LocalExportDerivatives._();

  /// Longest suffixes first so `.opus.bin.ogg` is never mistaken for an
  /// arbitrary `.ogg` while still matching the same id.
  static const List<String> _suffixes = [
    '.opus.incomplete',
    '.wav.part',
    '.opus.part',
    '.opus.bin.ogg',
    '.ogg',
    '.wav',
    '.opus.bin',
    '.opus',
  ];

  /// `<id>.ogg.tmp`, `<id>.ogg.tmp.1`, … from [OggOpus]'s exclusive scratch
  /// reservation. The suffix is a range, so a regex is required.
  static final RegExp _oggTemp = RegExp(r'\.ogg\.tmp(?:\.\d+)?$');

  /// `<id>.opus.part.<n>` / `<id>.wav.part.<n>`: numbered attempt temps a
  /// second or later pull/conversion takes when an older `.part` is still on
  /// disk. Like [_oggTemp] the suffix is a range, so a regex is required.
  static final RegExp _opusPartTemp = RegExp(r'\.opus\.part\.\d+$');
  static final RegExp _wavPartTemp = RegExp(r'\.wav\.part\.\d+$');

  /// Id-level names an explicit delete always considers, even when the
  /// directory cannot be listed. This is the historical deterministic set.
  static const List<String> _canonicalSuffixes = [
    '.wav',
    '.opus',
    '.ogg',
    '.opus.bin',
    '.opus.bin.ogg',
    '.opus.incomplete',
    '.opus.part',
    '.wav.part',
  ];

  /// A numeric id ending at the stem boundary: `<digits>.` or `<digits>_`.
  /// Leading zeros are allowed because [ExportCatalog.fileIdFromPath] parses
  /// `00123.opus` as id 123 for the catalogue and every other consumer.
  static final RegExp _idPrefix = RegExp(r'^\d+[._]');

  /// First-level canonical quarantine, with any leading-zero spelling.
  /// `00123.quarantined-…opus` is still a quarantine name, while a user label
  /// such as `00123_x.quarantined-1.opus` is not (the separator is `_`).
  static final RegExp _canonicalQuarantine = RegExp(r'^\d+\.quarantined-');

  /// Whether [name] is an App-written artifact of [fileId].
  ///
  /// Rejected: another id (`1234.opus` for 123, `0124.opus` for 123), a
  /// non-export name (`123.txt`), a name with a non-stem prefix
  /// (`123abc.wav`) and a first-level quarantine name
  /// (`123.quarantined-…opus`, which normally lives in `.quarantine/` anyway
  /// and is never deleted here). A user label may itself contain
  /// `.quarantined-` ([ExportCatalog.validateLabel] allows `x.quarantined-1`),
  /// so only the exact `<id>.quarantined-` prefix is refused;
  /// `123_x.quarantined-1.opus` stays an owned artifact.
  static bool isOwnedName(String name, int fileId) {
    if (!_idPrefix.hasMatch(name)) return false;
    if (_canonicalQuarantine.hasMatch(name)) return false;
    if (ExportCatalog.fileIdFromPath(name) != fileId) return false;
    return _suffixes.any(name.endsWith) ||
        _oggTemp.hasMatch(name) ||
        _opusPartTemp.hasMatch(name) ||
        _wavPartTemp.hasMatch(name);
  }

  /// First-level basenames an explicit delete may remove for [fileId].
  ///
  /// [selectedName] is the basename the user selected. The id always
  /// contributes the canonical names; when the selection is an owned artifact
  /// its stem also contributes every App-written derivative, so a labelled
  /// `<id>_label.ogg` is covered without depending on the listing. The set
  /// is built only from the id and from the selected owned stem: no
  /// subdirectory, other id or `123abc` lookalike can enter it.
  static Set<String> explicitDeleteNames(String selectedName, int fileId) {
    final names = <String>{
      for (final suffix in _canonicalSuffixes) '$fileId$suffix',
    };
    final stem = _stemForOwnedName(selectedName, fileId);
    if (stem != null) {
      for (final suffix in _suffixes) {
        names.add('$stem$suffix');
      }
      names.add('$stem.ogg.tmp');
    }
    return names;
  }

  /// The stem before the recognized App suffix, or null when [name] is not an
  /// owned artifact of [fileId].
  static String? _stemForOwnedName(String name, int fileId) {
    if (!isOwnedName(name, fileId)) return null;
    for (final suffix in _suffixes) {
      if (name.endsWith(suffix)) {
        return name.substring(0, name.length - suffix.length);
      }
    }
    final temp =
        _oggTemp.firstMatch(name) ??
        _opusPartTemp.firstMatch(name) ??
        _wavPartTemp.firstMatch(name);
    if (temp == null) return null;
    return name.substring(0, temp.start);
  }

  /// In-flight download/conversion scratch files: `.part` and the numbered
  /// attempt temps `.part.<n>`. Explicit delete skips them while the
  /// controller still reports a writer for the id.
  static bool isPartName(String name) =>
      name.endsWith('.part') ||
      _opusPartTemp.hasMatch(name) ||
      _wavPartTemp.hasMatch(name);

  /// Sidecar cache stems whose `.ogg` belongs to [sourceName].
  ///
  /// A raw `.opus` derives `<stem>.ogg`; the legacy `.opus.bin` path appended
  /// `.ogg` to the source name. A `.wav` owns no sidecar: its id's `.ogg` is
  /// the sibling `.opus` cache and must not be moved by a WAV rename.
  static List<String> sidecarStemsForSource(String sourceName) {
    if (sourceName.endsWith('.opus')) {
      return [sourceName.substring(0, sourceName.length - '.opus'.length)];
    }
    if (sourceName.endsWith('.opus.bin')) return [sourceName];
    return const [];
  }

  /// Whether [name] is `<stem>.ogg` or one of its `.tmp` / `.tmp.N` scratch
  /// names. Used after a rename to delete only the old stem's cache.
  static bool isSidecarForStem(String name, String stem) {
    final sidecar = '$stem.ogg';
    if (name == sidecar) return true;
    if (!name.startsWith('$sidecar.tmp')) return false;
    final scratch = name.substring(sidecar.length + '.tmp'.length);
    return scratch.isEmpty || RegExp(r'^\.\d+$').hasMatch(scratch);
  }
}
