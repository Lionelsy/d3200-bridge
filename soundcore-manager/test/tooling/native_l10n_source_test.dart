import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source-level localization hygiene for the native Runner Swift sources.
///
/// The menu bar / popover copy lives in `MenuBarStrings` (built-in `zh` table
/// plus the Dart-pushed `updateLocalization` payload); login-item copy moves
/// to Dart via the ASCII `reason` code. The only Chinese string literals the
/// Swift sources may keep are:
///  * `MenuBarStrings.zh` (the pre-push default table),
///  * `LoginItemService.swift`'s compatibility `detail` messages and the
///    XCTest registration guard,
///  * the two frozen state labels plus the `displayStatus` separator set in
///    `MenuBarPopover.swift` (protocol/parsing values, not copy).
///
/// Comments are ignored by [scanSwiftStringLiterals]; the scan is lexical so
/// it does not rely on line numbers in the production files.
void main() {
  final RegExp cjk = RegExp(
    r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\u3000-\u303f\uff00-\uffef]',
  );

  List<File> swiftFiles() {
    final files = Directory('macos/Runner')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.swift'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  String relativePath(File file) =>
      file.path.replaceAll('\\', '/').replaceFirst(RegExp(r'^\./'), '');

  int lineAt(String source, int index) =>
      '\n'.allMatches(source.substring(0, index)).length + 1;

  int lineEnd(String source, int index) =>
      '\n'.allMatches(source.substring(0, index)).length + 1;

  /// Parses the `MenuBarStrings.zh` literal values (resolving the two
  /// `MenuBarFrozenLabels` references from `MenuBarPopover.swift`).
  Map<String, String> parseSwiftZhTable(
    String stringsSource,
    String popoverSource,
  ) {
    final start = stringsSource.indexOf('static let zh = MenuBarStrings(');
    if (start < 0) fail('MenuBarStrings.swift has no zh table');
    final end = stringsSource.indexOf('\n  )', start);
    if (end < 0) fail('MenuBarStrings.zh is not terminated');
    final block = stringsSource.substring(start, end);
    final values = <String, String>{};
    for (final line in block.split('\n')) {
      final match = RegExp(r'^\s*(\w+):\s*(.+?),?\s*$').firstMatch(line);
      if (match == null) continue;
      final field = match.group(1)!;
      var raw = match.group(2)!.trim();
      if (raw.endsWith(',')) raw = raw.substring(0, raw.length - 1).trim();
      if (raw.startsWith('"') && raw.endsWith('"')) {
        values[field] = raw
            .substring(1, raw.length - 1)
            .replaceAll(r'\"', '"')
            .replaceAll(r'\\', '\\');
      } else if (raw.startsWith('MenuBarFrozenLabels.')) {
        final constant = raw.substring('MenuBarFrozenLabels.'.length);
        final pattern = RegExp(
          'static let ${RegExp.escape(constant)} = "([^"]+)"',
        );
        values[field] = pattern.firstMatch(popoverSource)!.group(1)!;
      }
    }
    return values;
  }

  test('scanner ignores comments and keeps string chunks around interpolation', () {
    const sample =
        '// 中文注释\n'
        'let a = "中文"\n'
        '/* 块注释 中文 */\n'
        'let b = "ASCII \\(value) 中文尾"\n';
    final texts = scanSwiftStringLiterals(
      sample,
    ).map((literal) => literal.text).where((text) => cjk.hasMatch(text));
    expect(texts.toList(), <String>['中文', ' 中文尾']);
  });

  group('Chinese literals stay confined to the whitelisted owners', () {
    late Map<String, List<SwiftStringLiteral>> hitsByFile;

    setUpAll(() {
      hitsByFile = <String, List<SwiftStringLiteral>>{};
      for (final file in swiftFiles()) {
        final hits = scanSwiftStringLiterals(file.readAsStringSync())
            .where((literal) => cjk.hasMatch(literal.text))
            .toList();
        if (hits.isNotEmpty) hitsByFile[relativePath(file)] = hits;
      }
    });

    test('only three Runner files carry Chinese string literals', () {
      expect(hitsByFile.keys.toSet(), <String>{
        'macos/Runner/MenuBar/MenuBarStrings.swift',
        'macos/Runner/MenuBar/MenuBarPopover.swift',
        'macos/Runner/LoginItemService.swift',
      });
    });

    test('MenuBarStrings.swift keeps its Chinese only in the zh table', () {
      final source = File(
        'macos/Runner/MenuBar/MenuBarStrings.swift',
      ).readAsStringSync();
      final popoverSource = File(
        'macos/Runner/MenuBar/MenuBarPopover.swift',
      ).readAsStringSync();
      final zhStart = source.indexOf('static let zh = MenuBarStrings(');
      final zhEnd = source.indexOf('\n  )', zhStart);
      expect(zhStart, greaterThanOrEqualTo(0));
      expect(zhEnd, greaterThan(zhStart));
      final firstLine = lineAt(source, zhStart);
      final lastLine = lineEnd(source, zhEnd);
      final hits = hitsByFile['macos/Runner/MenuBar/MenuBarStrings.swift']!;
      for (final hit in hits) {
        expect(
          hit.line,
          inInclusiveRange(firstLine, lastLine),
          reason: 'CJK literal outside MenuBarStrings.zh at line ${hit.line}',
        );
      }
      // 58 fields: 56 literal values + 2 frozen-label symbol references.
      expect(hits, hasLength(56));
      final zhBlock = source.substring(zhStart, zhEnd);
      expect(
        'MenuBarFrozenLabels.'.allMatches(zhBlock).length,
        2,
        reason: 'stateConnecting/stateTakeUnknown keep their single owner',
      );
      expect(
        zhBlock,
        contains('stateConnecting: MenuBarFrozenLabels.connecting,'),
      );
      expect(
        zhBlock,
        contains('stateTakeUnknown: MenuBarFrozenLabels.takeStateUnknown,'),
      );
      final fields = parseSwiftZhTable(source, popoverSource);
      expect(fields, hasLength(58));
      expect(fields['stateConnecting'], '正在连接…');
      expect(fields['stateTakeUnknown'], '录音状态待确认');
    });

    test('LoginItemService.swift keeps only compatibility copy and guard', () {
      final source = File(
        'macos/Runner/LoginItemService.swift',
      ).readAsStringSync();
      int rangeStart(String marker) {
        final at = source.indexOf(marker);
        if (at < 0) fail('missing marker: $marker');
        return lineAt(source, at);
      }

      int rangeEnd(String markerFrom, String endMarker) {
        final from = source.indexOf(markerFrom);
        if (from < 0) fail('missing marker: $markerFrom');
        final end = source.indexOf(endMarker, from + markerFrom.length);
        if (end < 0) fail('missing end marker: $endMarker');
        return lineEnd(source, end);
      }

      final messageStart = rangeStart('enum LoginItemMessage {');
      final messageEnd = rangeEnd('enum LoginItemMessage {', '\n}\n');
      const genericMarker =
          'private static func genericState(for nsError: NSError) '
          '-> LoginItemState {';
      final genericStart = rangeStart(genericMarker);
      final genericEnd = rangeEnd(genericMarker, '\n}\n\nenum LoginItemAvailability');
      const guardMarker =
          'private static func refuseRealRegistrationUnderTests() throws {';
      final guardStart = rangeStart(guardMarker);
      final guardEnd = rangeEnd(
        guardMarker,
        '/// Compares the *parent directory*',
      );

      final hits = hitsByFile['macos/Runner/LoginItemService.swift']!;
      for (final hit in hits) {
        final inMessages =
            hit.line >= messageStart && hit.line <= messageEnd;
        final inGeneric = hit.line >= genericStart && hit.line <= genericEnd;
        final inGuard = hit.line >= guardStart && hit.line <= guardEnd;
        expect(
          inMessages || inGeneric || inGuard,
          isTrue,
          reason: 'CJK literal outside the compatibility regions at line '
              '${hit.line}: "${hit.text}"',
        );
      }
      expect(
        hits
            .where(
              (hit) => hit.line >= messageStart && hit.line <= messageEnd,
            )
            .length,
        4,
        reason: 'the three compatibility messages use four literal fragments',
      );
      expect(
        hits
            .where((hit) => hit.line >= genericStart && hit.line <= genericEnd)
            .length,
        3,
        reason: 'operation-failed prefix plus the two full-width parentheses',
      );
      expect(
        hits.where((hit) => hit.line >= guardStart && hit.line <= guardEnd).length,
        1,
        reason: 'XCTest registration guard message',
      );
      expect(hits, hasLength(8));
    });

    test('MenuBarPopover.swift keeps only frozen labels and separators', () {
      final source = File(
        'macos/Runner/MenuBar/MenuBarPopover.swift',
      ).readAsStringSync();
      final connectingLine = lineAt(
        source,
        source.indexOf('static let connecting = "正在连接…"'),
      );
      final unknownLine = lineAt(
        source,
        source.indexOf('static let takeStateUnknown = "录音状态待确认"'),
      );
      final sepStart = source.indexOf(
        'private static let statusSeparators: Set<Character> = [',
      );
      expect(sepStart, greaterThanOrEqualTo(0));
      final sepEnd = source.indexOf(']', sepStart);
      final sepFirstLine = lineAt(source, sepStart);
      final sepLastLine = lineEnd(source, sepEnd);
      final hits = hitsByFile['macos/Runner/MenuBar/MenuBarPopover.swift']!;
      for (final hit in hits) {
        final allowed =
            hit.line == connectingLine ||
            hit.line == unknownLine ||
            (hit.line >= sepFirstLine && hit.line <= sepLastLine);
        expect(
          allowed,
          isTrue,
          reason: 'CJK literal outside the frozen labels/separators at line '
              '${hit.line}: "${hit.text}"',
        );
      }
      expect(
        hits.map((hit) => hit.text).toSet(),
        <String>{'正在连接…', '录音状态待确认', '，', '、', '：'},
      );
      expect(hits, hasLength(5));
      // UI copy is read from the table; the log line is pure ASCII.
      expect(
        source,
        contains(
          'NSLog("[MenuBar] more menu anchor missing; skip legacy menu")',
        ),
      );
      expect(source, contains('Text(strings.soundFieldLabel)'));
      expect(source, contains('Text(strings.recentAlerts)'));
    });
  });

  group('Swift and Dart menu-bar table contract', () {
    test('MenuBarStrings field names equal the Dart payload keys in order', () {
      final stringsSource = File(
        'macos/Runner/MenuBar/MenuBarStrings.swift',
      ).readAsStringSync();
      final swiftFields = RegExp(r'^\s*var (\w+): String$', multiLine: true)
          .allMatches(stringsSource)
          .map((match) => match.group(1)!)
          .toList();
      expect(swiftFields, hasLength(58));
      expect(stringsSource, contains('var revision: Int = 0'));
      expect(
        stringsSource,
        contains('func merging(_ values: [String: Any]) -> MenuBarStrings'),
      );

      final dartSource = File(
        'lib/l10n/menu_bar_localization.dart',
      ).readAsStringSync();
      final blockStart = dartSource.indexOf("'strings': <String, Object?>{");
      expect(blockStart, greaterThanOrEqualTo(0));
      final blockEnd = dartSource.indexOf('\n    },', blockStart);
      expect(blockEnd, greaterThan(blockStart));
      final stringsBlock = dartSource.substring(blockStart, blockEnd);
      final dartKeys = RegExp(r"'([A-Za-z][A-Za-z0-9]*)': l\.")
          .allMatches(stringsBlock)
          .map((match) => match.group(1)!)
          .toList();
      expect(dartKeys, swiftFields);
      expect(dartKeys.toSet(), swiftFields.toSet());
      expect(dartKeys, isNot(contains('locale')));
    });

    test('merging copies every known field and ignores everything else', () {
      final stringsSource = File(
        'macos/Runner/MenuBar/MenuBarStrings.swift',
      ).readAsStringSync();
      final swiftFields = RegExp(r'^\s*var (\w+): String$', multiLine: true)
          .allMatches(stringsSource)
          .map((match) => match.group(1)!)
          .toList();
      expect(swiftFields, hasLength(58));
      for (final field in swiftFields) {
        expect(
          stringsSource,
          contains('if let v = values["$field"] as? String { copy.$field = v }'),
          reason: 'merging must copy the String value for $field',
        );
      }
      // Exactly one read per known field; there is no loop or dynamic key
      // lookup that could pick up unknown keys or non-String values.
      expect('values["'.allMatches(stringsSource).length, 58);
      expect(stringsSource, isNot(contains('values["locale"]')));
      expect(stringsSource, contains('var copy = self'));
    });
  });
}

/// One string literal chunk found by [scanSwiftStringLiterals].
class SwiftStringLiteral {
  const SwiftStringLiteral(this.line, this.text);

  final int line;
  final String text;
}

/// Lexically scans Swift string literals, ignoring line and block comments.
///
/// Interpolations (`\(...)`) split the surrounding literal into chunks; the
/// scanner returns each chunk separately so a Chinese placeholder-free chunk
/// can be attributed to its source line. Nested string literals inside an
/// interpolation are not emitted (they are code, not part of the outer text).
List<SwiftStringLiteral> scanSwiftStringLiterals(String source) {
  final literals = <SwiftStringLiteral>[];
  var i = 0;
  var line = 1;
  final n = source.length;

  void addChunk(int startLine, String text) {
    literals.add(SwiftStringLiteral(startLine, text));
  }

  while (i < n) {
    final c = source[i];
    if (c == '\n') {
      line++;
      i++;
      continue;
    }
    if (c == '/' && i + 1 < n && source[i + 1] == '/') {
      final next = source.indexOf('\n', i);
      i = next < 0 ? n : next;
      continue;
    }
    if (c == '/' && i + 1 < n && source[i + 1] == '*') {
      var depth = 1;
      i += 2;
      while (i < n && depth > 0) {
        if (source.startsWith('/*', i)) {
          depth++;
          i += 2;
        } else if (source.startsWith('*/', i)) {
          depth--;
          i += 2;
        } else {
          if (source[i] == '\n') line++;
          i++;
        }
      }
      continue;
    }
    if (c == '"') {
      final startLine = line;
      if (source.startsWith('"""', i)) {
        i += 3;
        final buffer = StringBuffer();
        while (i < n && !source.startsWith('"""', i)) {
          if (source[i] == '\\' && i + 1 < n) {
            buffer.write(source[i]);
            if (source[i + 1] == '\n') line++;
            buffer.write(source[i + 1]);
            i += 2;
            continue;
          }
          if (source[i] == '\n') line++;
          buffer.write(source[i]);
          i++;
        }
        if (i < n) i += 3;
        addChunk(startLine, buffer.toString());
        continue;
      }
      i++;
      final buffer = StringBuffer();
      while (i < n && source[i] != '"') {
        if (source[i] == '\\' && i + 1 < n) {
          if (source[i + 1] == '(') {
            addChunk(startLine, buffer.toString());
            buffer.clear();
            i += 2;
            var depth = 1;
            while (i < n && depth > 0) {
              final ch = source[i];
              if (ch == '\n') line++;
              if (ch == '(') {
                depth++;
              } else if (ch == ')') {
                depth--;
              }
              i++;
            }
            continue;
          }
          final escape = source[i + 1];
          if (escape == 'n') {
            buffer.write('\n');
          } else if (escape == 't') {
            buffer.write('\t');
          } else if (escape == 'r') {
            buffer.write('\r');
          } else if (escape == '\\') {
            buffer.write('\\');
          } else if (escape == '"') {
            buffer.write('"');
          } else if (escape == "'") {
            buffer.write("'");
          } else if (escape == 'u' &&
              i + 2 < n &&
              source[i + 2] == '{') {
            final end = source.indexOf('}', i + 3);
            if (end > i) {
              buffer.writeCharCode(
                int.parse(source.substring(i + 3, end), radix: 16),
              );
              i = end + 1;
              continue;
            }
            buffer.write(source.substring(i, i + 2));
          } else {
            buffer.write(source.substring(i, i + 2));
          }
          i += 2;
          continue;
        }
        if (source[i] == '\n') line++;
        buffer.write(source[i]);
        i++;
      }
      if (i < n) i++;
      addChunk(startLine, buffer.toString());
      continue;
    }
    i++;
  }
  return literals;
}
