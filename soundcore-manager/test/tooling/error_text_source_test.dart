// Source guard: every user-facing error field goes through one of the
// three mappers. Behavioural tests cover each mapped path, but a new catch that
// assigns `e.toString()` directly would slip past them; this pins the shape of
// the production source as a second line of defence.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

/// Reads a library split into parts: [path] plus every `*.dart` file in the
/// sibling directory named after it, joined in deterministic order (parent
/// first, then parts sorted by path).
String _readWithParts(String path) {
  final partDir = path.substring(0, path.length - '.dart'.length);
  final parts = Directory(partDir)
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    path,
    ...parts.map((file) => file.path),
  ].map(_read).join('\n');
}

/// User-facing fields plus the aggregate variables that are later joined into
/// them. A regression shipped where `problems` collected
/// `'${basename}: $error'` and was then spliced into `errorMessage`; keeping
/// only `errorMessage|statusMessage` in the guard missed it.
const _sinkNames = <String>[
  'errorMessage',
  'statusMessage',
  'conversionFailures',
  'problems',
  'exportError',
  'rejected',
  'failures',
  'reasons',
  'wifiExportRejectedPaths',
];

final _sinkPattern = _sinkNames.join('|');
const _rawError = r'(?:\$\{?\s*(?:e|error)\b|(?:e|error)\.toString\(\))';

/// `errorMessage = ... $error` and the same for every aggregate sink.
final _rawIntoField = RegExp(
  '\\b(?:$_sinkPattern)\\b\\s*=\\s*[^;]*?$_rawError',
  dotAll: true,
);

/// `problems.add('... $error')` / `conversionFailures.add('$e')`.
final _rawIntoList = RegExp(
  '\\b(?:$_sinkPattern)\\b\\s*\\.\\s*add\\s*\\([^;]*?$_rawError',
  dotAll: true,
);

/// A local that captures raw exception text, e.g.
/// `final failure = '${p.basename(path)}: $error';`.
final _rawLocal = RegExp(
  '\\b(?:final|var|String)\\s+(\\w+)\\s*=\\s*[^;]*?$_rawError',
  dotAll: true,
);

int _lineOf(String source, int offset) =>
    '\n'.allMatches(source.substring(0, offset)).length + 1;

/// Every place raw exception text can reach a user field or an aggregate that
/// feeds one. Diagnostics such as `debugPrint('... $error')` are intentionally
/// not sinks.
List<String> rawExceptionSinkViolations(String source) {
  final violations = <String>[];
  for (final match in _rawIntoField.allMatches(source)) {
    violations.add(
      'raw exception assigned into a user/aggregate field '
      '(line ${_lineOf(source, match.start)})',
    );
  }
  for (final match in _rawIntoList.allMatches(source)) {
    violations.add(
      'raw exception added to an aggregate list '
      '(line ${_lineOf(source, match.start)})',
    );
  }
  for (final match in _rawLocal.allMatches(source)) {
    final name = match.group(1)!;
    final escaped = RegExp.escape(name);
    final intoField = RegExp(
      '\\b(?:$_sinkPattern)\\b\\s*=\\s*[^;]*?\\b$escaped\\b',
      dotAll: true,
    );
    final intoList = RegExp(
      '\\b(?:$_sinkPattern)\\b\\s*\\.\\s*add\\s*\\([^;]*?\\b$escaped\\b',
      dotAll: true,
    );
    if (intoField.hasMatch(source) || intoList.hasMatch(source)) {
      violations.add(
        'local `$name` holds raw exception text and flows into a '
        'user/aggregate field (line ${_lineOf(source, match.start)})',
      );
    }
  }
  return violations;
}

void main() {
  test('RecorderController never assigns a raw exception to a user field', () {
    final source = _readWithParts('lib/state/recorder_controller.dart');
    final rawAssignment = RegExp(
      r'(?:errorMessage|statusMessage)\s*=\s*[^;\n]*\$\{?\s*(?:e|error)\b',
    );

    expect(
      rawAssignment.hasMatch(source),
      isFalse,
      reason: 'map the exception first; log the original with logAppError',
    );
    expect(source, isNot(contains('_cleanWireError')));
    expect(source, contains('bleErrorText(e)'));
    expect(source, contains('wifiExportErrorText(e)'));
    expect(
      'logAppError('.allMatches(source).length,
      greaterThanOrEqualTo(6),
      reason: 'scan/connect/encrypt/wire/Wi-Fi start/Wi-Fi transfer',
    );
  });

  test('aggregate error variables never carry the raw exception', () {
    final source = _readWithParts('lib/state/recorder_controller.dart');

    expect(
      rawExceptionSinkViolations(source),
      isEmpty,
      reason:
          'conversionFailures/problems/exportError/rejected must hold a file '
          'name or a fixed reason; raw text goes to logAppError only',
    );
  });

  test('the aggregate guard catches the regression shape (and stays quiet)', () {
    // The exact regression: a local captures `$error`, a list collects it, and
    // the list is joined into errorMessage.
    expect(
      rawExceptionSinkViolations(
        r"final failure = '${p.basename(path)}: $error';"
        '\n'
        'conversionFailures.add(failure);\n'
        r"errorMessage = 'WAV 转码失败或文件不完整：${problems.join('; ')}';",
      ),
      isNotEmpty,
    );
    expect(
      rawExceptionSinkViolations(r"conversionFailures.add('${e}');"),
      isNotEmpty,
    );
    expect(
      rawExceptionSinkViolations(r"problems.add('convert failed: $error');"),
      isNotEmpty,
    );
    expect(
      rawExceptionSinkViolations(r"exportError = 'WAV 转码失败：$error';"),
      isNotEmpty,
    );
    expect(
      rawExceptionSinkViolations('exportError = error.toString();'),
      isNotEmpty,
    );

    // Clean shapes: a base name or a fixed reason + action, and raw text that
    // only goes to a diagnostic channel.
    expect(
      rawExceptionSinkViolations(
        'conversionFailures.add(p.basename(path));\n'
        "exportError = 'WAV 转码失败，请重新导出。';",
      ),
      isEmpty,
    );
    expect(
      rawExceptionSinkViolations(r"debugPrint('[WAV] failed: $error');"),
      isEmpty,
    );
  });

  test('BleService falls back to bleErrorText, never the raw string', () {
    final source = _read('lib/ble/ble_service.dart');

    expect(source, contains('return bleErrorText(e);'));
    expect(source, isNot(contains('return s;')));
    expect(source, contains('logAppError('));
  });

  test('WifiExportService emits mapped copy for every progress.error', () {
    final source = _readWithParts('lib/wifi/wifi_export_service.dart');

    expect(source, contains('error: wifiExportErrorText(e)'));
    expect(source, contains('error: softApTimeoutMessage'));
    expect(source, isNot(contains(r"error: '$e'")));
    expect(source, isNot(contains(r"error: '${e}'")));
  });

  test('BridgeService keeps the cross-line reducer on the live path', () {
    final source = _read('lib/platform/bridge_service.dart');

    expect(source, contains('nextBridgeHealth(_health.value, line)'));
  });
}
