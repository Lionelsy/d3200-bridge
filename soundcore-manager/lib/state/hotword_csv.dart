import 'hotword_store.dart';

/// Outcome of importing a CSV file into an existing dictionary.
class HotwordCsvImportResult {
  const HotwordCsvImportResult({
    required this.entries,
    required this.added,
    required this.updated,
    required this.skipped,
    required this.invalid,
  });

  final List<HotwordEntry> entries;
  final int added;
  final int updated;
  final int skipped;
  final int invalid;
}

/// Pure-Dart RFC-4180 CSV import/export for the hotword dictionary.
class HotwordCsv {
  HotwordCsv._();

  static const String _bom = '\uFEFF';
  static const String _termHeader = 'term';
  static const String _noteHeader = 'note';
  static const String _enabledHeader = 'enabled';
  static const List<int> _cnTermHeader = <int>[0x70ED, 0x8BCD]; // hotword
  static const List<int> _cnTermAltHeader = <int>[0x8BCD, 0x6761]; // entry
  static const List<int> _cnNoteHeader = <int>[0x5907, 0x6CE8]; // note
  static const List<int> _cnEnabledHeader = <int>[0x542F, 0x7528]; // enabled
  static const List<int> _cnYes = <int>[0x662F]; // yes
  static const List<int> _cnNo = <int>[0x5426]; // no
  static const List<int> _cnEnabledOff = <int>[0x7981, 0x7528]; // disabled

  /// Imports CSV text and merges it into [existing] by case-insensitive term.
  static HotwordCsvImportResult importCsv(
    String csv, {
    List<HotwordEntry> existing = const <HotwordEntry>[],
  }) {
    final text = csv.startsWith(_bom) ? csv.substring(1) : csv;
    final parsed = _parseRecords(text);
    var invalid = parsed.invalid;
    final rows = parsed.records;
    final working = List<HotwordEntry>.from(existing);
    final indexByKey = <String, int>{};
    for (var i = 0; i < working.length; i++) {
      final key = working[i].term.trim().toLowerCase();
      if (key.isEmpty) continue;
      indexByKey.putIfAbsent(key, () => i);
    }

    var added = 0;
    var updated = 0;
    var skipped = 0;
    var rowIndex = 0;
    _HeaderMapping? headerMapping;
    while (rowIndex < rows.length) {
      final row = rows[rowIndex];
      if (_isBlank(row.fields)) {
        rowIndex++;
        continue;
      }
      final mapping = _detectHeader(row.fields);
      if (mapping != null) {
        headerMapping = mapping;
        rowIndex++;
        continue;
      }
      final fields = row.fields;
      if (fields.length > 3 &&
          fields.skip(3).any((value) => value.trim().isNotEmpty)) {
        invalid++;
        rowIndex++;
        continue;
      }
      final effectiveMapping =
          headerMapping ?? _HeaderMapping.forColumns(fields.length);
      final termIndex = effectiveMapping.termIndex;
      final noteIndex = effectiveMapping.noteIndex;
      final enabledIndex = effectiveMapping.enabledIndex;
      final term = _fieldAt(fields, termIndex)?.trim() ?? '';
      if (term.isEmpty) {
        invalid++;
        rowIndex++;
        continue;
      }
      final hasNoteColumn = noteIndex != null;
      final hasEnabledColumn = enabledIndex != null;
      final incomingNote = hasNoteColumn
          ? (_fieldAt(fields, noteIndex) ?? '').trim()
          : null;
      final enabledRaw = hasEnabledColumn
          ? (_fieldAt(fields, enabledIndex) ?? '').trim()
          : null;
      final parsedEnabled = enabledRaw == null
          ? null
          : _parseEnabled(enabledRaw);
      if (hasEnabledColumn && parsedEnabled == null) {
        invalid++;
        rowIndex++;
        continue;
      }
      final key = term.toLowerCase();
      final existingIndex = indexByKey[key];
      if (existingIndex == null) {
        final entry = HotwordEntry(
          id: newHotwordId(),
          term: term,
          note: incomingNote ?? '',
          enabled: parsedEnabled ?? true,
        );
        indexByKey[key] = working.length;
        working.add(entry);
        added++;
      } else {
        final current = working[existingIndex];
        final nextNote = hasNoteColumn ? incomingNote! : current.note;
        final nextEnabled = hasEnabledColumn
            ? parsedEnabled!
            : current.enabled;
        if (current.note == nextNote && current.enabled == nextEnabled) {
          skipped++;
        } else {
          working[existingIndex] = current.copyWith(
            note: nextNote,
            enabled: nextEnabled,
          );
          updated++;
        }
      }
      rowIndex++;
    }
    return HotwordCsvImportResult(
      entries: List<HotwordEntry>.unmodifiable(working),
      added: added,
      updated: updated,
      skipped: skipped,
      invalid: invalid,
    );
  }

  /// Exports the dictionary as UTF-8 BOM CSV with `term,note,enabled` so
  /// macOS spreadsheet tools open Chinese terms correctly.
  static String exportCsv(List<HotwordEntry> entries) {
    final buffer = StringBuffer(_bom)
      ..write('$_termHeader,$_noteHeader,$_enabledHeader\r\n');
    for (final entry in entries) {
      final term = entry.term.trim();
      if (term.isEmpty) continue;
      buffer
        ..write(_escape(term))
        ..write(',')
        ..write(_escape(entry.note.trim()))
        ..write(',')
        ..write(entry.enabled ? 'true' : 'false')
        ..write('\r\n');
    }
    return buffer.toString();
  }

  /// Sample CSV template (with BOM) ready to edit and re-import.
  static String sampleTemplate() => '$_bom'
      '$_termHeader,$_noteHeader,$_enabledHeader\r\n'
      'ExampleTerm,Optional note,true\r\n';

  static String _escape(String value) {
    if (value.contains(',') ||
        value.contains('"') ||
        value.contains('\n') ||
        value.contains('\r')) {
      return '"${value.replaceAll('"', '""')}"';
    }
    return value;
  }

  static bool _isBlank(List<String> fields) =>
      fields.every((field) => field.trim().isEmpty);

  static String? _fieldAt(List<String> fields, int? index) {
    if (index == null || index < 0 || index >= fields.length) return null;
    return fields[index];
  }

  static bool _matchesCodePoints(String value, List<int> codePoints) {
    final runes = value.runes.toList(growable: false);
    if (runes.length != codePoints.length) return false;
    for (var index = 0; index < runes.length; index++) {
      if (runes[index] != codePoints[index]) return false;
    }
    return true;
  }

  static String _normalizeHeader(String value) {
    final trimmed = value.trim();
    final lower = trimmed.toLowerCase();
    if (lower == _termHeader ||
        _matchesCodePoints(trimmed, _cnTermHeader) ||
        _matchesCodePoints(trimmed, _cnTermAltHeader)) {
      return 'term';
    }
    if (lower == _noteHeader || _matchesCodePoints(trimmed, _cnNoteHeader)) {
      return 'note';
    }
    if (lower == _enabledHeader ||
        _matchesCodePoints(trimmed, _cnEnabledHeader)) {
      return 'enabled';
    }
    return '';
  }

  static _HeaderMapping? _detectHeader(List<String> fields) {
    final roles = fields.map(_normalizeHeader).toList();
    if (!roles.contains('term')) return null;
    return _HeaderMapping(
      termIndex: roles.indexOf('term'),
      noteIndex: roles.contains('note') ? roles.indexOf('note') : null,
      enabledIndex: roles.contains('enabled')
          ? roles.indexOf('enabled')
          : null,
    );
  }

  static bool? _parseEnabled(String raw) {
    final trimmed = raw.trim();
    final lower = trimmed.toLowerCase();
    if (lower.isEmpty) return true;
    if (lower == '1' ||
        lower == 'true' ||
        lower == 'yes' ||
        lower == 'y' ||
        lower == 'on' ||
        _matchesCodePoints(trimmed, _cnYes) ||
        _matchesCodePoints(trimmed, _cnEnabledHeader)) {
      return true;
    }
    if (lower == '0' ||
        lower == 'false' ||
        lower == 'no' ||
        lower == 'n' ||
        lower == 'off' ||
        _matchesCodePoints(trimmed, _cnNo) ||
        _matchesCodePoints(trimmed, _cnEnabledOff)) {
      return false;
    }
    return null;
  }

  static ({List<_CsvRecord> records, int invalid}) _parseRecords(String input) {
    final records = <_CsvRecord>[];
    var invalid = 0;
    var index = 0;
    final length = input.length;
    while (index < length) {
      while (index < length &&
          (input.codeUnitAt(index) == 0x0A ||
              input.codeUnitAt(index) == 0x0D)) {
        index++;
      }
      if (index >= length) break;
      final fields = <String>[];
      var recordInvalid = false;
      while (true) {
        if (index < length && input.codeUnitAt(index) == 0x22) {
          index++;
          final buffer = StringBuffer();
          var closed = false;
          while (index < length) {
            final code = input.codeUnitAt(index);
            if (code == 0x22) {
              if (index + 1 < length &&
                  input.codeUnitAt(index + 1) == 0x22) {
                buffer.write('"');
                index += 2;
                continue;
              }
              closed = true;
              index++;
              break;
            }
            buffer.writeCharCode(code);
            index++;
          }
          if (!closed) recordInvalid = true;
          fields.add(buffer.toString());
          if (index < length && input.codeUnitAt(index) != 0x2C) {
            if (input.codeUnitAt(index) != 0x0D &&
                input.codeUnitAt(index) != 0x0A) {
              recordInvalid = true;
              while (index < length &&
                  input.codeUnitAt(index) != 0x2C &&
                  input.codeUnitAt(index) != 0x0D &&
                  input.codeUnitAt(index) != 0x0A) {
                index++;
              }
            }
          }
        } else {
          final start = index;
          while (index < length) {
            final code = input.codeUnitAt(index);
            if (code == 0x2C || code == 0x0D || code == 0x0A) break;
            index++;
          }
          fields.add(input.substring(start, index));
        }
        if (index < length && input.codeUnitAt(index) == 0x2C) {
          index++;
          if (index >= length) {
            fields.add('');
            break;
          }
          continue;
        }
        if (index < length && input.codeUnitAt(index) == 0x0D) {
          index++;
          if (index < length && input.codeUnitAt(index) == 0x0A) {
            index++;
          }
        } else if (index < length && input.codeUnitAt(index) == 0x0A) {
          index++;
        }
        break;
      }
      if (recordInvalid) {
        invalid++;
        continue;
      }
      records.add(_CsvRecord(fields));
    }
    return (records: records, invalid: invalid);
  }
}

class _HeaderMapping {
  const _HeaderMapping({
    required this.termIndex,
    required this.noteIndex,
    required this.enabledIndex,
  });

  factory _HeaderMapping.forColumns(int count) => _HeaderMapping(
    termIndex: 0,
    noteIndex: count >= 2 ? 1 : null,
    enabledIndex: count >= 3 ? 2 : null,
  );

  final int termIndex;
  final int? noteIndex;
  final int? enabledIndex;
}

class _CsvRecord {
  const _CsvRecord(this.fields);
  final List<String> fields;
}

/// Top-level aliases matching the pure helper style used by the state layer.
HotwordCsvImportResult importHotwordCsv(
  String csv, {
  List<HotwordEntry> existing = const <HotwordEntry>[],
}) => HotwordCsv.importCsv(csv, existing: existing);

HotwordCsvImportResult parseHotwordCsv(
  String csv, {
  List<HotwordEntry> existing = const <HotwordEntry>[],
}) => HotwordCsv.importCsv(csv, existing: existing);

String exportHotwordCsv(List<HotwordEntry> entries) =>
    HotwordCsv.exportCsv(entries);

String hotwordCsvSampleTemplate() => HotwordCsv.sampleTemplate();
