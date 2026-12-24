import 'package:anker_recorder/state/hotword_csv.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:flutter_test/flutter_test.dart';

HotwordEntry _entry(
  String term, {
  String? id,
  String note = '',
  bool enabled = true,
}) => HotwordEntry(
  id: id ?? 'id_${term}_${note}_$enabled',
  term: term,
  note: note,
  enabled: enabled,
);

void main() {
  group('HotwordCsv.importCsv', () {
    test('imports UTF-8 BOM CSV with English headers and CRLF', () {
      const csv =
          '\uFEFFterm,note,enabled\r\n'
          'Anker,company,true\r\n'
          'soundcore,,false\r\n';
      final result = HotwordCsv.importCsv(csv);
      expect(result.added, 2);
      expect(result.updated, 0);
      expect(result.skipped, 0);
      expect(result.invalid, 0);
      expect(result.entries.map((entry) => entry.term), ['Anker', 'soundcore']);
      expect(result.entries[0].note, 'company');
      expect(result.entries[0].enabled, isTrue);
      expect(result.entries[1].note, '');
      expect(result.entries[1].enabled, isFalse);
    });

    test('accepts Chinese headers with any column order', () {
      const csv =
          '启用,备注,热词\r\n'
          '否,备注一,词条一\r\n'
          '是,,词条二\r\n';
      final result = HotwordCsv.importCsv(csv);
      expect(result.invalid, 0);
      expect(result.added, 2);
      expect(result.entries[0].term, '词条一');
      expect(result.entries[0].note, '备注一');
      expect(result.entries[0].enabled, isFalse);
      expect(result.entries[1].term, '词条二');
      expect(result.entries[1].enabled, isTrue);

      final alt = HotwordCsv.importCsv('词条,启用\n测试,是\n');
      expect(alt.entries.single.term, '测试');
      expect(alt.entries.single.enabled, isTrue);
    });

    test('handles LF, blank lines and single-column input without header', () {
      final result = HotwordCsv.importCsv(
        'Anker\n\n  \nsoundcore\nAnker\r\n',
      );
      expect(result.added, 2);
      expect(result.skipped, 1);
      expect(result.invalid, 0);
      expect(result.entries.map((entry) => entry.term), ['Anker', 'soundcore']);
      expect(result.entries.every((entry) => entry.enabled), isTrue);
    });

    test('maps headerless two- and three-column rows', () {
      final two = HotwordCsv.importCsv('Anker,company\nsoundcore,audio\n');
      expect(two.added, 2);
      expect(two.entries[0].note, 'company');
      expect(two.entries[0].enabled, isTrue);
      expect(two.entries[1].note, 'audio');

      final three = HotwordCsv.importCsv(
        'Anker,company,no\nsoundcore,,yes\n',
      );
      expect(three.added, 2);
      expect(three.entries[0].note, 'company');
      expect(three.entries[0].enabled, isFalse);
      expect(three.entries[1].enabled, isTrue);
    });

    test('parses RFC-4180 quotes, escaped quotes, commas and embedded newlines', () {
      const csv =
          'term,note,enabled\r\n'
          '"An,ker","line one\nline ""two""",true\r\n'
          '"quote ""term""",simple,false\r\n';
      final result = HotwordCsv.importCsv(csv);
      expect(result.invalid, 0);
      expect(result.added, 2);
      expect(result.entries[0].term, 'An,ker');
      expect(result.entries[0].note, 'line one\nline "two"');
      expect(result.entries[1].term, 'quote "term"');
      expect(result.entries[1].note, 'simple');
      expect(result.entries[1].enabled, isFalse);
    });

    test('treats a single-column CSV with a header as term-only', () {
      final result = HotwordCsv.importCsv('term\nAnker\nsoundcore\n');
      expect(result.invalid, 0);
      expect(result.added, 2);
      expect(result.entries.map((entry) => entry.note), ['', '']);
    });

    test('merges into existing entries case-insensitively and preserves ids', () {
      final existing = [
        _entry('Anker', id: 'keep-a', note: 'old', enabled: true),
        _entry('soundcore', id: 'keep-b', note: '', enabled: false),
      ];
      const csv =
          'term,note,enabled\r\n'
          'anker,new,false\r\n'
          'SOUNDCORE,,false\r\n'
          'newterm,fresh,true\r\n';
      final result = HotwordCsv.importCsv(csv, existing: existing);
      expect(result.added, 1);
      expect(result.updated, 1);
      expect(result.skipped, 1);
      expect(result.invalid, 0);
      expect(result.entries, hasLength(3));
      expect(result.entries[0].id, 'keep-a');
      expect(result.entries[0].term, 'Anker');
      expect(result.entries[0].note, 'new');
      expect(result.entries[0].enabled, isFalse);
      expect(result.entries[1].id, 'keep-b');
      expect(result.entries[1].enabled, isFalse);
      expect(result.entries[2].term, 'newterm');
      expect(result.entries[2].note, 'fresh');
      expect(result.entries[2].enabled, isTrue);
    });

    test('duplicate rows within one file update the same entry', () {
      final result = HotwordCsv.importCsv(
        'term,note,enabled\r\nAnker,first,true\r\nanker,second,false\r\n',
      );
      expect(result.added, 1);
      expect(result.updated, 1);
      expect(result.skipped, 0);
      expect(result.entries, hasLength(1));
      expect(result.entries.single.note, 'second');
      expect(result.entries.single.enabled, isFalse);
    });

    test('missing note column preserves existing note', () {
      final existing = [_entry('Anker', id: 'a', note: 'kept')];
      final result = HotwordCsv.importCsv(
        'term,enabled\nAnker,false\n',
        existing: existing,
      );
      expect(result.updated, 1);
      expect(result.entries.single.note, 'kept');
      expect(result.entries.single.enabled, isFalse);
    });

    test('counts invalid rows: blank terms, bad enabled, extra fields, malformed quotes', () {
      const csv =
          'term,note,enabled\r\n'
          ',missing term,true\r\n'
          'bad-enabled,,maybe\r\n'
          'extra,n,t,true\r\n'
          'good,,true\r\n'
          'unterminated,"quote,true\r\n';
      final result = HotwordCsv.importCsv(csv);
      expect(result.added, 1);
      expect(result.invalid, 4);
      expect(result.entries.single.term, 'good');
    });

    test('supports 1/0, yes/no, on/off and Chinese boolean tokens', () {
      final result = HotwordCsv.importCsv(
        'term,note,enabled\n'
        'a,,1\n'
        'b,,0\n'
        'c,,yes\n'
        'd,,no\n'
        'e,,on\n'
        'f,,off\n'
        'g,,是\n'
        'h,,否\n'
        'i,,禁用\n'
        'j,,启用\n'
        'k,,true\n',
      );
      expect(result.invalid, 0);
      expect(
        result.entries.map((entry) => entry.enabled).toList(),
        [true, false, true, false, true, false, true, false, false, true, true],
      );
    });

    test('empty input returns existing entries unchanged', () {
      final existing = [_entry('Anker', id: 'a')];
      final result = HotwordCsv.importCsv('\uFEFF\r\n\n', existing: existing);
      expect(result.entries, existing);
      expect(result.added, 0);
      expect(result.updated, 0);
      expect(result.skipped, 0);
      expect(result.invalid, 0);
    });
  });

  group('HotwordCsv.exportCsv', () {
    test('writes UTF-8 BOM, header, CRLF and escapes special characters', () {
      final csv = HotwordCsv.exportCsv([
        _entry('Anker', note: 'simple'),
        _entry('An,ker', note: 'quote "x"'),
        _entry('line\nbreak', note: 'line\rbreak', enabled: false),
        _entry('   '),
      ]);
      expect(csv.startsWith('\uFEFFterm,note,enabled\r\n'), isTrue);
      expect(csv, contains('Anker,simple,true\r\n'));
      expect(csv, contains('"An,ker","quote ""x""",true\r\n'));
      expect(csv, contains('"line\nbreak","line\rbreak",false\r\n'));
      expect(csv, isNot(contains(',,true')));
    });

    test('export -> import round-trips entries', () {
      final entries = [
        _entry('Anker', note: 'company "official"'),
        _entry('中文热词', note: '备注,带逗号', enabled: false),
      ];
      final result = HotwordCsv.importCsv(HotwordCsv.exportCsv(entries));
      expect(result.invalid, 0);
      expect(result.added, 2);
      expect(result.entries[0].term, 'Anker');
      expect(result.entries[0].note, 'company "official"');
      expect(result.entries[1].term, '中文热词');
      expect(result.entries[1].note, '备注,带逗号');
      expect(result.entries[1].enabled, isFalse);
    });

    test('sample template has BOM, header and one importable example', () {
      final template = HotwordCsv.sampleTemplate();
      expect(template.startsWith('\uFEFFterm,note,enabled\r\n'), isTrue);
      final imported = HotwordCsv.importCsv(template);
      expect(imported.added, 1);
      expect(imported.invalid, 0);
      expect(imported.entries.single.term, 'ExampleTerm');
      expect(imported.entries.single.enabled, isTrue);
    });

    test('top-level helper aliases delegate to the class', () {
      final imported = importHotwordCsv('term\nAnker\n');
      expect(imported.added, 1);
      expect(parseHotwordCsv('term\nAnker\n').added, 1);
      final exported = exportHotwordCsv([_entry('Anker')]);
      expect(exported, HotwordCsv.exportCsv([_entry('Anker')]));
      expect(hotwordCsvSampleTemplate(), HotwordCsv.sampleTemplate());
    });
  });
}
