import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Source-level localization hygiene for the Dart library sources.
///
/// User-visible copy lives in the ARB catalogs under `lib/l10n/`. Every other
/// `lib/**/*.dart` file may only contain a Chinese string literal when it is:
///  * a forbidden-to-translate data match (a broadcast-name heuristic or the
///    diagnostics password redaction regex),
///  * part of the pure transcription-preset data table,
///  * a compatibility / logic token kept for the existing tests or wire/state
///    contracts (rename template tokens, legacy status/error comparisons, the
///    zh error-sniffing gates and const compatibility constants), or
///  * an argument of a logging call (`debugPrint`, `logAppError`, `log`,
///    `_log`, `print`).
///
/// The scan is lexical: it understands single/double quotes, triple-quoted
/// strings, raw strings, escapes, adjacent string concatenation, comments
/// (including nested block comments) and strings inside interpolations. It
/// never relies on line numbers in production sources.
void main() {
  group('Dart string literal scanner', () {
    test('ignores line, documentation and nested block comments', () {
      const source =
          '// 中文注释\n'
          '/// 文档注释 中文\n'
          "/* 块注释 中文 '字符串' */\n"
          '/* outer /* nested 中文 */ still 中文 */\n'
          "const ascii = 'plain';\n"
          "const chinese = '中文';\n";
      final hits = scanDartStringLiterals(
        source,
      ).where((literal) => containsCjk(literal.text)).toList();
      expect(hits.map((literal) => literal.text).toList(), <String>['中文']);
      expect(hits.single.line, 6);
      expect(hits.single.snippet, contains('中文'));
    });

    test('handles quote styles, escapes, raw strings and triple quotes', () {
      final source = <String>[
        'final a = "双引号中文";',
        "final b = '''三引号",
        "中文''';",
        'final c = """多行',
        '中文""";',
        r"final d = r'原始\n中文';",
        r"final e = r'''raw 三引号中文''';",
        r"final f = '转义\'中文\'';",
        r"final g = '\u4e2d\u6587\u{6587}';",
        r"final h = r'\u4e2d\u6587';",
      ].join('\n');
      final texts = scanDartStringLiterals(source)
          .map((literal) => literal.text)
          .where(containsCjk)
          .toList();
      expect(texts, <String>[
        '双引号中文',
        '三引号\n中文',
        '多行\n中文',
        r'原始\n中文',
        'raw 三引号中文',
        "转义'中文'",
        '中文文',
      ]);
      // Raw strings do not decode unicode escapes.
      expect(
        scanDartStringLiterals(r"final h = r'\u4e2d\u6587';")
            .single
            .text,
        r'\u4e2d\u6587',
      );
    });

    test('scans strings inside interpolations and tracks chunks', () {
      const source = r'''
final a = '前缀 ${flag ? '内层中文' : ''} 尾中文';
final b = 'simple $name 中文';
final c = '${'嵌套中文'}';
final d = '${map['键中文']}';
''';
      final literals = scanDartStringLiterals(source);
      final texts = literals
          .map((literal) => literal.text)
          .where(containsCjk)
          .toList();
      expect(
        texts,
        containsAll(<String>['内层中文', '前缀  尾中文', 'simple  中文', '嵌套中文', '键中文']),
      );
      final outer = literals.firstWhere(
        (literal) => literal.text.startsWith('前缀 '),
      );
      expect(outer.hasInterpolation, isTrue);
      expect(outer.pattern, contains('\u0000'));
      expect(outer.text, isNot(contains('内层中文')));
    });

    test('concatenates adjacent string literals and keeps operator operands', () {
      // A multiline string drops the newline right after the opening quotes,
      // so an extra blank line places the first literal on line 2.
      const source = r'''

const a = '中'
    '文';
const b = 'a' /* 注释中文 */ 'b中文';
const c = r'raw' '中文';
const d = '普通' + '中文';
''';
      final hits = scanDartStringLiterals(
        source,
      ).where((literal) => containsCjk(literal.text)).toList();
      expect(
        hits.map((literal) => literal.text).toList(),
        <String>['中文', 'ab中文', 'raw中文', '普通', '中文'],
      );
      expect(hits.first.line, 2);
      expect(hits.first.hasInterpolation, isFalse);
    });

    test('tracks only log-call arguments as loggable', () {
      const source = r'''
void demo() {
  logAppError('日志中文', StateError('x'));
  debugPrint('调试中文');
  _log('私有日志中文');
  log('普通日志中文');
  log?.call('回调日志中文');
  widget.log('方法日志中文');
  Text('界面中文');
  final normal = '普通中文';
  logAppError(prefix + '拼接日志中文', error);
  logAppError(foo('嵌套日志中文'), error);
}
''';
      final cjkLiterals = scanDartStringLiterals(
        source,
      ).where((literal) => containsCjk(literal.text)).toList();
      expect(cjkLiterals, hasLength(10));
      final loggable = <String>{
        '日志中文',
        '调试中文',
        '私有日志中文',
        '普通日志中文',
        '回调日志中文',
        '方法日志中文',
        '拼接日志中文',
        '嵌套日志中文',
      };
      for (final literal in cjkLiterals) {
        expect(
          literal.inLogCall,
          loggable.contains(literal.text),
          reason: 'unexpected log classification for "${literal.text}"',
        );
        expect(
          allowanceReasonFor('lib/state/example.dart', literal),
          literal.inLogCall ? isNotNull : isNull,
          reason: 'log allowance must only cover log call arguments',
        );
      }
      final violations = findHygieneViolations(<String, String>{
        'lib/state/example.dart': source,
      });
      expect(violations, hasLength(2));
      expect(violations.join('\n'), contains('界面中文'));
      expect(violations.join('\n'), contains('普通中文'));
    });

    test('reports ordinary Chinese literals with path, line and snippet', () {
      const source = "const x = 1;\nconst y = '普通中文';\n";
      final violations = findHygieneViolations(<String, String>{
        'lib/ui/example.dart': source,
      });
      expect(violations, hasLength(1));
      expect(violations.single, contains('lib/ui/example.dart:2:'));
      expect(violations.single, contains('普通中文'));
    });

    test('whitelist matches exact file and literal content only', () {
      final ad = scanDartStringLiterals(
        "const a = '录音';\nconst b = '录音 ';\n",
      );
      expect(
        allowanceReasonFor('lib/ble/advertisement.dart', ad[0]),
        isNotNull,
      );
      expect(allowanceReasonFor('lib/ble/advertisement.dart', ad[1]), isNull);
      expect(allowanceReasonFor('lib/platform/app_log.dart', ad[0]), isNull);

      final diagnostics = scanDartStringLiterals(
        r"final a = r'\u5bc6\u7801[ \t]*[=:\uFF1A][ \t]*';",
      );
      expect(
        allowanceReasonFor('lib/platform/diagnostics_export.dart',
            diagnostics.single),
        isNotNull,
      );
      final literalPasswordRegex = scanDartStringLiterals(
        r"final b = r'密码[ \t]*[=:：][ \t]*';",
      );
      expect(
        allowanceReasonFor('lib/platform/diagnostics_export.dart',
            literalPasswordRegex.single),
        isNotNull,
      );
      final plainPassword = scanDartStringLiterals("const b = '密码';");
      expect(
        allowanceReasonFor('lib/platform/diagnostics_export.dart',
            plainPassword.single),
        isNull,
      );

      final presets = scanDartStringLiterals(
        "const note = '本地服务';\nconst extra = '额外中文';\n",
      );
      expect(
        allowanceReasonFor('lib/platform/transcription_presets.dart',
            presets[0]),
        isNotNull,
      );
      expect(
        allowanceReasonFor('lib/platform/transcription_presets.dart',
            presets[1]),
        isNull,
      );

      // A syntactic lookalike that is not the exact literal is rejected.
      final interpolated = scanDartStringLiterals(
        r"const a = '${value}录音';",
      );
      expect(
        allowanceReasonFor('lib/ble/advertisement.dart', interpolated.single),
        isNull,
      );
    });
  });

  group('lib source hygiene', () {
    late Map<String, String> sources;
    late List<String> excludedL10nFiles;
    late int cjkLiteralCount;
    late List<String> violations;

    setUpAll(() {
      final lib = Directory('lib');
      expect(
        lib.existsSync(),
        isTrue,
        reason: 'flutter test must run from the package root',
      );
      final files = lib
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      sources = <String, String>{};
      excludedL10nFiles = <String>[];
      for (final file in files) {
        final relative = p.relative(file.path).replaceAll('\\', '/');
        if (relative.startsWith('lib/l10n/')) {
          excludedL10nFiles.add(relative);
          continue;
        }
        sources[relative] = file.readAsStringSync();
      }
      cjkLiteralCount = 0;
      for (final source in sources.values) {
        cjkLiteralCount += scanDartStringLiterals(
          source,
        ).where((literal) => containsCjk(literal.text)).length;
      }
      violations = findHygieneViolations(sources);
    });

    test('positive control: scans lib sources and excludes lib/l10n', () {
      expect(sources.length, greaterThanOrEqualTo(70));
      expect(excludedL10nFiles, isNotEmpty);
      expect(
        sources.keys.any((path) => path.startsWith('lib/l10n/')),
        isFalse,
      );
      expect(sources.containsKey('lib/ble/advertisement.dart'), isTrue);
      expect(
        sources.containsKey('lib/platform/transcription_presets.dart'),
        isTrue,
      );
      expect(
        cjkLiteralCount,
        greaterThan(0),
        reason: 'the scanner must still see allowed Chinese literals',
      );
    });

    test('no unwhitelisted Chinese string literals remain in lib/**', () {
      expect(
        violations,
        isEmpty,
        reason:
            'Chinese string literals outside lib/l10n must either move to the '
            'localized catalog or be covered by an exact allowlist entry:\n'
            '${violations.join('\n')}',
      );
    });
  });
}

/// One string literal found by [scanDartStringLiterals].
class DartStringLiteral {
  DartStringLiteral({
    required this.line,
    required this.offset,
    required this.text,
    required this.pattern,
    required this.inLogCall,
    required this.hasInterpolation,
    required this.snippet,
  });

  /// 1-based line where the first piece of the literal starts.
  final int line;

  /// Character offset of the first piece in the source.
  final int offset;

  /// Decoded literal text with interpolation expressions removed.
  final String text;

  /// Decoded literal text with `\u0000` standing for each interpolation.
  final String pattern;

  /// True when the literal sits inside arguments of a logging call.
  final bool inLogCall;

  /// True when at least one `$name` or `${...}` interpolation is present.
  final bool hasInterpolation;

  /// Source spelling with newlines collapsed (for failure messages).
  final String snippet;
}

/// Lexically scans Dart string literals, ignoring comments.
///
/// Adjacent literals are concatenated into one result; strings inside
/// interpolation expressions are scanned recursively and reported as separate
/// literals.
List<DartStringLiteral> scanDartStringLiterals(String source) {
  final scanner = _DartLiteralScanner(source);
  scanner.scanCode(stopAtCloseBrace: false);
  return scanner.literals;
}

/// Finds Chinese string literals that are not covered by an exact allowance.
///
/// [sources] maps a POSIX-style relative path to its Dart source text. Results
/// are formatted as `path:line: snippet` for direct failure messages.
List<String> findHygieneViolations(Map<String, String> sources) {
  final violations = <String>[];
  for (final entry in sources.entries) {
    final literals = scanDartStringLiterals(entry.value)
      ..sort((a, b) => a.offset.compareTo(b.offset));
    for (final literal in literals) {
      if (!containsCjk(literal.text)) continue;
      if (allowanceReasonFor(entry.key, literal) != null) continue;
      violations.add('${entry.key}:${literal.line}: ${literal.snippet}');
    }
  }
  return violations;
}

/// Returns the reason a Chinese literal is allowed, or `null` when it is not.
String? allowanceReasonFor(String path, DartStringLiteral literal) {
  if (literal.inLogCall) return 'log call argument';
  final entries = _allowances[path];
  if (entries == null) return null;
  for (final entry in entries) {
    if (entry.matches(literal)) return entry.description;
  }
  return null;
}

/// True for CJK unified ideographs, compatibility ideographs and extensions.
bool containsCjk(String text) {
  for (final rune in text.runes) {
    if (_isCjkCodePoint(rune)) return true;
  }
  return false;
}

bool _isCjkCodePoint(int rune) {
  return (rune >= 0x3400 && rune <= 0x4DBF) ||
      (rune >= 0x4E00 && rune <= 0x9FFF) ||
      (rune >= 0xF900 && rune <= 0xFAFF) ||
      (rune >= 0x2F800 && rune <= 0x2FA1F) ||
      (rune >= 0x20000 && rune <= 0x2A6DF) ||
      (rune >= 0x2A700 && rune <= 0x2EBEF) ||
      (rune >= 0x2EBF0 && rune <= 0x2EE5F) ||
      (rune >= 0x30000 && rune <= 0x323AF);
}

class _LiteralAllowance {
  _LiteralAllowance.exact(this.description, Set<String> values)
    : _values = values,
      _predicate = null;

  _LiteralAllowance.matching(
    this.description,
    bool Function(DartStringLiteral literal) predicate,
  ) : _values = const <String>{},
      _predicate = predicate;

  final String description;
  final Set<String> _values;
  final bool Function(DartStringLiteral literal)? _predicate;

  bool matches(DartStringLiteral literal) {
    final predicate = _predicate;
    if (predicate != null) return predicate(literal);
    if (literal.hasInterpolation) return false;
    return _values.contains(literal.text);
  }
}

bool _isDiagnosticsPasswordRegex(DartStringLiteral literal) {
  final text = literal.text;
  final hasLabel = text.contains('密码') || text.contains(r'\u5bc6\u7801');
  if (!hasLabel) return false;
  // The shared value lookahead names SSID/API keys; the Wi-Fi password pattern
  // starts with the label followed by whitespace and a colon separator.
  final valueLookahead =
      text.contains('api[_-]?key') && text.contains('SSID');
  final passwordLabel =
      (text.startsWith('密码') || text.startsWith(r'\u5bc6\u7801')) &&
      text.contains(r'[ \t]*') &&
      (text.contains(r'[=:') || text.contains('[:：='));
  return valueLookahead || passwordLabel;
}

final Map<String, List<_LiteralAllowance>> _allowances =
    <String, List<_LiteralAllowance>>{
      // Forbidden-to-translate data matching.
      'lib/ble/advertisement.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Legacy broadcast-name heuristic token for soundcore devices.',
          const <String>{'录音'},
        ),
      ],
      'lib/platform/diagnostics_export.dart': <_LiteralAllowance>[
        _LiteralAllowance.matching(
          'Credential redaction regex label for the Chinese password word '
          '(written literally or as a regex unicode escape).',
          _isDiagnosticsPasswordRegex,
        ),
      ],

      // Pure data table; the settings page maps preset ids to localized copy.
      'lib/platform/transcription_presets.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Preset notes and local label held in the pure preset data table.',
          const <String>{
            '官方服务：地址不要带 /v1；该模型使用语言数组，语言请留空',
            '地址自带 /openai，不要再加 /v1；语言保留你当前填写的内容',
            '本地服务',
            '本地 OpenAI 兼容服务的默认端口；模型留空用服务端默认；无需 API Key',
            '原生 /inference 批量上传、免 Key；语言保留你当前填写的内容',
          },
        ),
      ],

      // Compatibility and logic literals kept for existing tests/contracts.
      'lib/ui/widgets/batch_rename_dialog.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Rename template tokens, their parser regex and legacy token names.',
          const <String>{
            '{原名称}',
            '{序号}',
            '{序号:02}',
            '{日期}',
            '{时间}',
            r'\{(原名称|original|日期|date|时间|time|(?:序号|seq)(?::\d+)?)\}',
            '原名称',
            '日期',
            '时间',
          },
        ),
      ],
      'lib/ble/realtime_stream/models.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Legacy progress-message prefix used by the throttle key.',
          const <String>{'实时接收 '},
        ),
      ],
      'lib/state/transcript_text.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Legacy speaker-line regex.',
          const <String>{r'^说话人\s+([^：\r\n]+)：'},
        ),
      ],
      'lib/ble/ble_error_text.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Chinese error-sniffing tokens for the compatibility path.',
          const <String>{'请', '重试', '重新'},
        ),
      ],
      'lib/wifi/wifi_export_error.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Chinese error-sniffing tokens for the compatibility path.',
          const <String>{'已取消', '设备拒绝', '请', '重试', '重新'},
        ),
      ],
      'lib/platform/bridge_health.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Const compatibility constants for microphone-permission health copy.',
          const <String>{
            '麦克风权限未授予，无声检测已停用，请在系统设置中允许 D3200 Bridge 使用麦克风',
            '麦克风权限未授予，回读检测受限',
            '在系统设置中允许麦克风',
          },
        ),
      ],
      'lib/platform/bridge_health_notify.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Legacy retry wording stripped from dedupe keys.',
          const <String>{'（正在重试）', '，正在重试'},
        ),
      ],
      'lib/platform/asr_transport.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Const compatibility default for invalid API key format.',
          const <String>{'API Key 格式无效：不能包含空格、换行或非 ASCII 字符，请重新输入'},
        ),
      ],
      'lib/state/app_settings_store.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Default success message on the const settings result.',
          const <String>{'已保存'},
        ),
      ],
      'lib/state/recorder_controller.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Legacy status classifier tokens and error-clear comparison for '
          'directly assigned Chinese strings kept by existing tests.',
          const <String>{
            '正在准备设备',
            '正在播放',
            '正在准备播放',
            '正在获取录音列表',
            '录音中',
            '录音中 · ',
            '无法导出 WAV，请重试',
          },
        ),
      ],
      'lib/state/recorder_controller/connection_lifecycle.dart':
          <_LiteralAllowance>[
            _LiteralAllowance.exact(
              'Legacy directly assigned status comparison used when clearing '
              'the optimistic preparing-device label.',
              const <String>{'正在准备设备…'},
            ),
          ],
      'lib/state/recorder_controller/local_library.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Legacy directly assigned error-message comparison.',
          const <String>{'无法准备播放，录音已保留，请重试'},
        ),
        _LiteralAllowance.exact(
          'Log-only reason constant passed to logAppError.',
          const <String>{'转写库读取失败，已停止写盘'},
        ),
      ],
      'lib/platform/asr_service/take_session.dart': <_LiteralAllowance>[
        _LiteralAllowance.exact(
          'Log-only reconnect reason interpolated into the reconnect log line.',
          const <String>{'WebSocket 关闭'},
        ),
      ],
    };

const Set<String> _logCallNames = <String>{
  'debugPrint',
  'logAppError',
  'log',
  '_log',
  'print',
};

class _DartLiteralScanner {
  _DartLiteralScanner(this.source);

  final String source;
  final List<DartStringLiteral> literals = <DartStringLiteral>[];
  final List<String?> _callStack = <String?>[];

  int _index = 0;
  int _line = 1;

  int get _length => source.length;

  bool _isIdentStart(int code) =>
      (code >= 0x41 && code <= 0x5A) ||
      (code >= 0x61 && code <= 0x7A) ||
      code == 0x5F ||
      code == 0x24;

  bool _isIdentPart(int code) =>
      _isIdentStart(code) || (code >= 0x30 && code <= 0x39);

  bool _isRawPrefixAllowed(int index) {
    if (index == 0) return true;
    return !_isIdentPart(source.codeUnitAt(index - 1));
  }

  bool _isStringStartAt(int index) {
    if (index >= _length) return false;
    final code = source.codeUnitAt(index);
    if (code == 0x27 || code == 0x22) return true;
    if (code == 0x72 && index + 1 < _length) {
      final next = source.codeUnitAt(index + 1);
      return (next == 0x27 || next == 0x22) && _isRawPrefixAllowed(index);
    }
    return false;
  }

  void _skipBlockComment() {
    var depth = 1;
    _index += 2;
    while (_index < _length && depth > 0) {
      if (source.startsWith('/*', _index)) {
        depth++;
        _index += 2;
      } else if (source.startsWith('*/', _index)) {
        depth--;
        _index += 2;
      } else {
        if (source.codeUnitAt(_index) == 0x0A) _line++;
        _index++;
      }
    }
  }

  void _skipWhitespaceAndComments() {
    while (_index < _length) {
      final code = source.codeUnitAt(_index);
      if (code == 0x20 || code == 0x09 || code == 0x0D || code == 0x0A) {
        if (code == 0x0A) _line++;
        _index++;
        continue;
      }
      if (code == 0x2F && _index + 1 < _length) {
        final next = source.codeUnitAt(_index + 1);
        if (next == 0x2F) {
          final newline = source.indexOf('\n', _index + 2);
          _index = newline < 0 ? _length : newline;
          continue;
        }
        if (next == 0x2A) {
          _skipBlockComment();
          continue;
        }
      }
      break;
    }
  }

  String? _calleeBefore(int parenIndex) {
    var j = parenIndex - 1;
    bool isSpace(int code) =>
        code == 0x20 || code == 0x09 || code == 0x0D || code == 0x0A;
    while (j >= 0 && isSpace(source.codeUnitAt(j))) {
      j--;
    }
    if (j < 0) return null;
    final identEnd = j + 1;
    while (j >= 0 && _isIdentPart(source.codeUnitAt(j))) {
      j--;
    }
    final name = source.substring(j + 1, identEnd);
    if (name == 'call') {
      var k = j;
      while (k >= 0 && isSpace(source.codeUnitAt(k))) {
        k--;
      }
      if (k >= 0 && source.codeUnitAt(k) == 0x2E) {
        k--;
        if (k >= 0 && source.codeUnitAt(k) == 0x3F) k--;
        while (k >= 0 && isSpace(source.codeUnitAt(k))) {
          k--;
        }
        final receiverEnd = k + 1;
        while (k >= 0 && _isIdentPart(source.codeUnitAt(k))) {
          k--;
        }
        if (source.substring(k + 1, receiverEnd) == 'log') return 'log';
      }
    }
    return name.isEmpty ? null : name;
  }

  void scanCode({required bool stopAtCloseBrace}) {
    var braceDepth = 0;
    while (_index < _length) {
      final code = source.codeUnitAt(_index);
      if (code == 0x0A) {
        _line++;
        _index++;
        continue;
      }
      if (code == 0x2F && _index + 1 < _length) {
        final next = source.codeUnitAt(_index + 1);
        if (next == 0x2F) {
          final newline = source.indexOf('\n', _index + 2);
          _index = newline < 0 ? _length : newline;
          continue;
        }
        if (next == 0x2A) {
          _skipBlockComment();
          continue;
        }
      }
      if (_isStringStartAt(_index)) {
        _parseString();
        continue;
      }
      if (code == 0x28) {
        _callStack.add(_calleeBefore(_index));
        _index++;
        continue;
      }
      if (code == 0x29) {
        if (_callStack.isNotEmpty) _callStack.removeLast();
        _index++;
        continue;
      }
      if (stopAtCloseBrace) {
        if (code == 0x7B) {
          braceDepth++;
          _index++;
          continue;
        }
        if (code == 0x7D) {
          if (braceDepth == 0) {
            _index++;
            return;
          }
          braceDepth--;
          _index++;
          continue;
        }
      }
      _index++;
    }
  }

  void _parseString() {
    final startOffset = _index;
    final startLine = _line;
    final chunks = <String>[];
    final patternBuffer = StringBuffer();
    final buffer = StringBuffer();
    var hasInterpolation = false;

    while (true) {
      var raw = false;
      if (source.codeUnitAt(_index) == 0x72) {
        raw = true;
        _index++;
      }
      final quote = source[_index];
      final delimiter = source.startsWith(quote * 3, _index)
          ? quote * 3
          : quote;
      _index += delimiter.length;

      while (_index < _length) {
        if (source.startsWith(delimiter, _index)) {
          _index += delimiter.length;
          break;
        }
        final code = source.codeUnitAt(_index);
        if (code == 0x0A) {
          _line++;
          if (delimiter.length == 1) break;
          buffer.writeCharCode(code);
          _index++;
          continue;
        }
        if (!raw && code == 0x5C) {
          _readEscape(buffer);
          continue;
        }
        if (!raw && code == 0x24) {
          if (_index + 1 < _length) {
            final next = source.codeUnitAt(_index + 1);
            if (next == 0x7B) {
              final piece = buffer.toString();
              chunks.add(piece);
              patternBuffer
                ..write(piece)
                ..write('\u0000');
              buffer.clear();
              hasInterpolation = true;
              _index += 2;
              scanCode(stopAtCloseBrace: true);
              continue;
            }
            if (_isIdentStart(next)) {
              final piece = buffer.toString();
              chunks.add(piece);
              patternBuffer
                ..write(piece)
                ..write('\u0000');
              buffer.clear();
              hasInterpolation = true;
              _index += 2;
              while (_index < _length &&
                  _isIdentPart(source.codeUnitAt(_index))) {
                _index++;
              }
              continue;
            }
          }
        }
        buffer.writeCharCode(code);
        _index++;
      }
      final piece = buffer.toString();
      chunks.add(piece);
      patternBuffer.write(piece);
      buffer.clear();

      final savedIndex = _index;
      final savedLine = _line;
      _skipWhitespaceAndComments();
      if (_index < _length && _isStringStartAt(_index)) {
        continue;
      }
      _index = savedIndex;
      _line = savedLine;
      break;
    }

    final text = chunks.join();
    final pattern = hasInterpolation ? patternBuffer.toString() : text;
    final snippet = source
        .substring(startOffset, _index)
        .replaceAll('\r', ' ')
        .replaceAll('\n', ' ');
    literals.add(
      DartStringLiteral(
        line: startLine,
        offset: startOffset,
        text: text,
        pattern: pattern,
        inLogCall: _callStack.any(
          (callee) => callee != null && _logCallNames.contains(callee),
        ),
        hasInterpolation: hasInterpolation,
        snippet: snippet,
      ),
    );
  }

  void _readEscape(StringBuffer buffer) {
    if (_index + 1 >= _length) {
      _index++;
      return;
    }
    final next = source.codeUnitAt(_index + 1);
    if (next == 0x0A) {
      _line++;
      _index += 2;
      return;
    }
    if (next == 0x78 && _index + 3 < _length) {
      final value = int.tryParse(
        source.substring(_index + 2, _index + 4),
        radix: 16,
      );
      if (value != null) {
        buffer.write(String.fromCharCode(value));
        _index += 4;
        return;
      }
    }
    if (next == 0x75) {
      if (_index + 2 < _length && source.codeUnitAt(_index + 2) == 0x7B) {
        final end = source.indexOf('}', _index + 3);
        if (end > _index) {
          final value = int.tryParse(
            source.substring(_index + 3, end),
            radix: 16,
          );
          if (value != null) {
            buffer.write(String.fromCharCode(value));
            _index = end + 1;
            return;
          }
        }
      } else if (_index + 5 < _length) {
        final value = int.tryParse(
          source.substring(_index + 2, _index + 6),
          radix: 16,
        );
        if (value != null) {
          buffer.write(String.fromCharCode(value));
          _index += 6;
          return;
        }
      }
    }
    const simpleEscapes = <int, int>{
      0x6E: 0x0A,
      0x74: 0x09,
      0x72: 0x0D,
      0x62: 0x08,
      0x66: 0x0C,
      0x76: 0x0B,
    };
    final mapped = simpleEscapes[next];
    buffer.writeCharCode(mapped ?? next);
    _index += 2;
  }
}
