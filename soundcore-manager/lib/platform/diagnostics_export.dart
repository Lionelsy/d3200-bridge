import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'audio_input_service.dart';
import 'bridge_log.dart';
import 'bridge_service.dart';
import 'asr_service.dart';

/// Result of writing one sanitized diagnostics bundle.
@immutable
class DiagnosticsExportResult {
  const DiagnosticsExportResult({
    required this.path,
    required this.bytes,
    required this.sections,
    required this.redactions,
  });

  /// Path of the written text file (the timestamped file when the destination
  /// was a directory).
  final String path;

  /// UTF-8 byte length of the written file.
  final int bytes;

  /// Section identifiers in output order.
  final List<String> sections;

  /// Total number of redaction replacements applied before writing.
  final int redactions;
}

/// Redacts credentials, home paths, Wi-Fi details and Bluetooth addresses.
///
/// Returns the redacted text and how many replacements were made. The function
/// is pure and idempotent: running it on its own output leaves the text
/// unchanged.
({String text, int replacements}) redactDiagnosticsText(
  String input, {
  required String homeDirectory,
}) {
  var text = input;
  var replacements = 0;

  void apply(RegExp pattern, String Function(Match match) replace) {
    text = text.replaceAllMapped(pattern, (match) {
      replacements++;
      return replace(match);
    });
  }

  // 1. Home directory: the literal value first (empty and root are skipped),
  // then a user-home pattern fallback so another account's path is hidden too.
  if (homeDirectory.isNotEmpty && homeDirectory != '/') {
    apply(RegExp(RegExp.escape(homeDirectory)), (_) => '~');
  }
  apply(RegExp(r'/Us' r'ers/[^/\s]+'), (_) => '~');

  // 2. Raw header-validation exceptions: remove the message line, any source
  //    lines and the caret marker together so neither the quoted header value
  //    nor its printed source survives. The negative lookahead keeps the rule
  //    idempotent once the placeholder is in place.
  final headerBlock = RegExp(
    r'(?:FormatException:[ \t]*)?Invalid HTTP header field value:(?!\s*<redacted>)[^\r\n]*(?:\r?\n(?!\d{4}-\d{2}-\d{2}T)[^\r\n]*){0,8}?\r?\n[ \t]*\^[ \t]*(?=\r?\n|$)',
  );
  apply(headerBlock, (_) => '<redacted>');
  final headerLine = RegExp(
    r'(?:FormatException:[ \t]*)?Invalid HTTP header field value:(?!\s*<redacted>)[^\r\n]*',
  );
  apply(headerLine, (_) => '<redacted>');

  // 3. Authorization headers before the generic Bearer rule.
  apply(
    RegExp(
      r'authorization[ \t]*:[ \t]*bearer[ \t]+(?!<redacted>)[^\r\n]*',
      caseSensitive: false,
    ),
    (_) => 'Authorization: Bearer <redacted>',
  );

  // 4. Standalone Bearer tokens, including quoted or spaced multi-token values.
  apply(
    RegExp(
      r'\bBearer[ \t]+"(?:[^"\\\r\n]|\\.)*"',
      caseSensitive: false,
    ),
    (_) => 'Bearer <redacted>',
  );
  apply(
    RegExp(
      r'^[ \t]*Bearer[ \t]+(?!<redacted>)[^\r\n]+',
      caseSensitive: false,
      multiLine: true,
    ),
    (_) => 'Bearer <redacted>',
  );
  final bearer = RegExp(
    r'\bBearer[ \t]+(?!<redacted>)[A-Za-z0-9._~+/=-]{6,}(?:[ \t]+[A-Za-z0-9._~+/=-]{6,})*',
    caseSensitive: false,
  );
  apply(bearer, (_) => 'Bearer <redacted>');

  // Values run to the end of the line unless another labelled secret begins
  // on the same line, so spaces inside SSIDs and passphrases are covered too.
  const value = r'''(?:"[^"\r\n]*"?|'[^'\r\n]*'?|[^\r\n]*?)'''
      r'''(?=[ \t]+(?:api[_-]?key|token|secret|passwd|password|SSID)\b[ \t]*[:=：]|[ \t]*密码[ \t]*[:：=]|[\r\n]|$)''';

  // 5. Generic key/value credentials.
  apply(
    RegExp(
      r'\b(api[_-]?key|token|secret|passwd|password)\b[ \t]*[:=：][ \t]*'
      '$value',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}=<redacted>',
  );

  // 6. Provider-style secret prefixes (including non-ASCII keys).
  final prefixSecret = RegExp(r'''sk-[^\s"'\\<>\r\n]{6,}''');
  apply(prefixSecret, (_) => 'sk-<redacted>');

  // 7. Wi-Fi network names and SSIDs.
  apply(
    RegExp(r'WiFi-\d{6,}', caseSensitive: false),
    (_) => '<wifi-ssid>',
  );
  apply(
    RegExp(
      r'\bSSID\b[ \t]*[:=：][ \t]*'
      '$value',
      caseSensitive: false,
    ),
    (_) => 'SSID=<redacted>',
  );

  // 8. Wi-Fi password labels, including the Chinese label.
  apply(
    RegExp(r'密码[ \t]*[:：=][ \t]*' '$value'),
    (_) => '密码=<redacted>',
  );

  // 9. Bluetooth addresses in either separator style.
  apply(
    RegExp(
      r'(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?![:-][0-9a-f]{2})',
      caseSensitive: false,
    ),
    (_) => '<bt-address>',
  );

  // 10. Second pass over the token patterns for nested or split remnants.
  apply(bearer, (_) => 'Bearer <redacted>');
  apply(prefixSecret, (_) => 'sk-<redacted>');

  return (text: text, replacements: replacements);
}

/// Builds a single redacted diagnostics text file from bounded log tails, the
/// startup summary and a point-in-time audio input snapshot.
class DiagnosticsExporter {
  DiagnosticsExporter({
    this._bridgeLogFile,
    this._asrLogFile,
    this._audioInputSnapshot,
    this._homeDirectory,
    this._maxLinesPerLog = 400,
    this._maxBytesPerLog = 512 * 1024,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Production entry point; constructing it performs no I/O and resolves
  /// platform sources lazily inside [exportBundle].
  static final DiagnosticsExporter instance = DiagnosticsExporter();

  final File? _bridgeLogFile;
  final File? _asrLogFile;
  final Future<AudioInputStatus> Function()? _audioInputSnapshot;
  final String? _homeDirectory;
  final int _maxLinesPerLog;
  final int _maxBytesPerLog;
  final DateTime Function() _clock;

  static const List<String> _sections = <String>[
    'startup',
    'audioInput',
    'bridgeLog',
    'asrLog',
  ];

  Future<DiagnosticsExportResult> exportBundle({
    required String destinationPath,
  }) async {
    final now = _clock();
    final File bridgeFile;
    if (_bridgeLogFile != null) {
      bridgeFile = _bridgeLogFile;
    } else {
      try {
        await BridgeService.instance.flushLog();
      } catch (_) {}
      bridgeFile = BridgeService.instance.logFile;
    }
    final File asrFile = _asrLogFile ?? AsrService.instance.logFile;
    final snapshotReader =
        _audioInputSnapshot ??
        () => MethodChannelAudioInputService().refresh();

    final bridgeTail = await _readLogTail(
      bridgeFile,
      lines: _maxLinesPerLog,
      maxBytes: _maxBytesPerLog,
    );
    final asrTail = await _readLogTail(
      asrFile,
      lines: _maxLinesPerLog,
      maxBytes: _maxBytesPerLog,
    );

    final startupBody = _startupBody(bridgeTail);
    final audioBody = await _audioInputBody(snapshotReader);
    final header = StringBuffer()
      ..writeln('# 诊断信息')
      ..writeln('- 生成时间: ${now.toIso8601String()}')
      ..writeln(
        '- 系统: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      )
      ..writeln('- Dart: ${Platform.version}')
      ..writeln('- 日志上限: $_maxLinesPerLog 行 / $_maxBytesPerLog 字节（每份）');

    final raw = StringBuffer()
      ..write(header)
      ..writeln()
      ..writeln('## 启动耗时')
      ..writeln(startupBody)
      ..writeln()
      ..writeln('## 音频输入')
      ..writeln(audioBody)
      ..writeln()
      ..writeln('## 桥接日志')
      ..writeln(bridgeTail.body)
      ..writeln()
      ..writeln('## ASR 日志')
      ..writeln(asrTail.body);

    final home = _homeDirectory ?? Platform.environment['HOME'] ?? '';
    final redacted = redactDiagnosticsText(raw.toString(), homeDirectory: home);
    final bytes = utf8.encode(redacted.text);

    var targetPath = destinationPath;
    if (FileSystemEntity.isDirectorySync(destinationPath)) {
      final stamp =
          '${now.year.toString().padLeft(4, '0')}'
          '${now.month.toString().padLeft(2, '0')}'
          '${now.day.toString().padLeft(2, '0')}-'
          '${now.hour.toString().padLeft(2, '0')}'
          '${now.minute.toString().padLeft(2, '0')}'
          '${now.second.toString().padLeft(2, '0')}';
      targetPath = p.join(
        destinationPath,
        'soundcore-diagnostics-$stamp.txt',
      );
    }

    final target = File(targetPath);
    final temporary = File('$targetPath.tmp');
    try {
      await target.parent.create(recursive: true);
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(targetPath);
    } catch (error) {
      try {
        if (await temporary.exists()) {
          await temporary.delete();
        }
      } catch (_) {}
      if (error is FileSystemException) {
        throw FileSystemException(error.message, targetPath, error.osError);
      }
      throw FileSystemException('无法写入诊断包：$error', targetPath);
    }

    return DiagnosticsExportResult(
      path: targetPath,
      bytes: bytes.length,
      sections: _sections,
      redactions: redacted.replacements,
    );
  }

  Future<({String tail, String body})> _readLogTail(
    File file, {
    required int lines,
    required int maxBytes,
  }) async {
    try {
      if (!await file.exists()) return (tail: '', body: '(文件不存在)');
      if (await file.length() == 0) return (tail: '', body: '(空)');
      final tail = await readBridgeLogTail(
        file,
        lines: lines,
        maxBytes: maxBytes,
      );
      if (tail.isEmpty) return (tail: '', body: '(空)');
      return (tail: tail, body: tail);
    } catch (_) {
      return (tail: '', body: '(日志不可读)');
    }
  }

  String _startupBody(({String tail, String body}) bridge) {
    if (bridge.body == '(文件不存在)') return '(文件不存在)';
    if (bridge.body == '(日志不可读)') return '(日志不可读)';
    if (bridge.tail.isEmpty) return '(无 [Startup] 记录)';
    final lines = bridge.tail
        .split('\n')
        .where((line) => line.contains('[Startup]'))
        .toList(growable: false);
    if (lines.isEmpty) return '(无 [Startup] 记录)';
    return lines.join('\n');
  }

  Future<String> _audioInputBody(
    Future<AudioInputStatus> Function() reader,
  ) async {
    AudioInputStatus status;
    try {
      status = await reader().timeout(const Duration(seconds: 2));
    } catch (_) {
      return '(音频输入快照不可用)';
    }
    final buffer = StringBuffer()
      ..writeln('supported: ${status.supported}')
      ..writeln('pluginInstalled: ${status.pluginInstalled}')
      ..writeln('deviceId: ${status.deviceId ?? '-'}')
      ..writeln('isDefault: ${status.isDefault ?? '-'}')
      ..writeln('defaultInputName: ${status.defaultInputName ?? ''}');
    return buffer.toString().trimRight();
  }
}
