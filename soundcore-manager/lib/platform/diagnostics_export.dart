import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../l10n/app_l10n.dart';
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
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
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

  // 1b. URL userinfo credentials (`scheme://user:pass@host`).
  apply(
    RegExp(
      r'(https?|wss?|ftp)://(?!<redacted>@)[^/\s?#@]+@',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}://<redacted>@',
  );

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

  // 3. Authorization headers (any scheme or unschemed value) before the
  //    generic Bearer rule.
  apply(
    RegExp(
      r'''authorization["']?[ \t]*:[ \t]*bearer(?![ \t]+<redacted>)[ \t]+[^\r\n]*''',
      caseSensitive: false,
    ),
    (_) => 'Authorization: Bearer <redacted>',
  );
  apply(
    RegExp(
      r'''authorization["']?[ \t]*:(?![ \t]*(?:bearer[ \t]+)?<redacted>(?:[ \t]*$|[ \t]*[\r\n]))[ \t]*\S[^\r\n]*''',
      caseSensitive: false,
      multiLine: true,
    ),
    (_) => 'Authorization: <redacted>',
  );

  // 3b. Sensitive URL query parameters (iFlytek/mirror/presigned URLs carry
  //     credentials or signatures in the query string). Run before header/key
  //     assignments so adjacent non-sensitive query params stay intact.
  apply(
    RegExp(
      r'''([?&](?:%61uthorization|authorization|signature|signa|token|apiSecret|api_secret|accessToken|access_token|apiKey|api_key|appid|app_id|auth|key|x-amz-signature|x-amz-credential|x-amz-security-token|ossaccesskeyid)=)(?!<redacted>)([^&#\s"']*)''',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}<redacted>',
  );

  // Values run to the end of the line unless bounded by JSON punctuation or
  // another labelled secret on the same line, so spaces inside SSIDs and
  // passphrases are covered too. The non-ASCII password label and full-width
  // colon stay data-driven.
  const value =
      r'''(?:"(?:[^"\\\r\n]|\\.)*"(?=[ \t]*[,}\]])|'(?:[^'\\\r\n]|\\.)*'(?=[ \t]*[,}\]])|'''
      r'''(?:"[^"\r\n]*"?|'[^'\r\n]*'?|[^\r\n]*?)'''
      r'''(?=[ \t]+["']?(?:api[_-]?key|api[_-]?secret|access[_-]?token|token|secret|passwd|password|SSID)\b["']?[ \t]*[=:\uFF1A]|[ \t]*\u5bc6\u7801[ \t]*[=:\uFF1A]|[\r\n]|$))''';

  // 3c. Provider-specific API headers and JSON credential fields.
  apply(
    RegExp(
      r'''\b(api[_-]?secret|access[_-]?token|x-api-access-key|x-api-app-key|x-api-resource-id|x-api-key|xi-api-key)\b["']?[ \t]*[:=](?![ \t]*<redacted>)[ \t]*'''
      '$value',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}: <redacted>',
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
      r'^[ \t]*Bearer(?![ \t]+<redacted>)[ \t]+[^\r\n]+',
      caseSensitive: false,
      multiLine: true,
    ),
    (_) => 'Bearer <redacted>',
  );
  final bearer = RegExp(
    r'\bBearer(?![ \t]+<redacted>)[ \t]+[A-Za-z0-9._~+/=-]{6,}(?:[ \t]+[A-Za-z0-9._~+/=-]{6,})*',
    caseSensitive: false,
  );
  apply(bearer, (_) => 'Bearer <redacted>');

  // 5. Generic key/value credentials (including JSON-quoted key names).
  apply(
    RegExp(
      r'''\b(api[_-]?key|token|secret|passwd|password)\b["']?[ \t]*[=:\uFF1A](?![ \t]*<redacted>)[ \t]*'''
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
      r'''\bSSID\b["']?[ \t]*[=:\uFF1A](?![ \t]*<redacted>)[ \t]*'''
      '$value',
      caseSensitive: false,
    ),
    (_) => 'SSID=<redacted>',
  );

  // 8. Wi-Fi password labels, including the Chinese label.
  apply(
    RegExp(
      r'''\u5bc6\u7801["']?[ \t]*[=:\uFF1A](?![ \t]*<redacted>)[ \t]*'''
      '$value',
    ),
    (_) => l.diagRedactedPassword,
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

/// Structured outcome of reading one log tail for the diagnostics bundle.
///
/// The startup summary branches on this state instead of comparing localized
/// placeholder text.
enum _LogTailState { ok, empty, missing, unreadable }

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
    // One locale snapshot drives the header, placeholders, comparisons and
    // redaction so they can never disagree within a single export.
    final l = AppL10n.current;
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
      l10n: l,
    );
    final asrTail = await _readLogTail(
      asrFile,
      lines: _maxLinesPerLog,
      maxBytes: _maxBytesPerLog,
      l10n: l,
    );

    final startupBody = _startupBody(bridgeTail, l);
    final audioBody = await _audioInputBody(snapshotReader, l);
    final header = StringBuffer()
      ..writeln(l.diagHeaderTitle)
      ..writeln(l.diagHeaderGeneratedAt(now.toIso8601String()))
      ..writeln(
        l.diagHeaderSystem(
          '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
        ),
      )
      ..writeln('- Dart: ${Platform.version}')
      ..writeln(l.diagHeaderLogLimit(_maxLinesPerLog, _maxBytesPerLog));

    final raw = StringBuffer()
      ..write(header)
      ..writeln()
      ..writeln(l.diagSectionStartup)
      ..writeln(startupBody)
      ..writeln()
      ..writeln(l.diagSectionAudioInput)
      ..writeln(audioBody)
      ..writeln()
      ..writeln(l.diagSectionBridgeLog)
      ..writeln(bridgeTail.body)
      ..writeln()
      ..writeln(l.diagSectionAsrLog)
      ..writeln(asrTail.body);

    final home = _homeDirectory ?? Platform.environment['HOME'] ?? '';
    final redacted = redactDiagnosticsText(
      raw.toString(),
      homeDirectory: home,
      l10n: l,
    );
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
      throw FileSystemException(l.diagWriteFailed('$error'), targetPath);
    }

    return DiagnosticsExportResult(
      path: targetPath,
      bytes: bytes.length,
      sections: _sections,
      redactions: redacted.replacements,
    );
  }

  Future<({String tail, String body, _LogTailState state})> _readLogTail(
    File file, {
    required int lines,
    required int maxBytes,
    required AppLocalizations l10n,
  }) async {
    try {
      if (!await file.exists()) {
        return (tail: '', body: l10n.diagLogMissing, state: _LogTailState.missing);
      }
      if (await file.length() == 0) {
        return (tail: '', body: l10n.diagLogEmpty, state: _LogTailState.empty);
      }
      final tail = await readBridgeLogTail(
        file,
        lines: lines,
        maxBytes: maxBytes,
      );
      if (tail.isEmpty) {
        return (tail: '', body: l10n.diagLogEmpty, state: _LogTailState.empty);
      }
      return (tail: tail, body: tail, state: _LogTailState.ok);
    } catch (_) {
      return (
        tail: '',
        body: l10n.diagLogUnreadable,
        state: _LogTailState.unreadable,
      );
    }
  }

  String _startupBody(
    ({String tail, String body, _LogTailState state}) bridge,
    AppLocalizations l10n,
  ) {
    switch (bridge.state) {
      case _LogTailState.missing:
        return l10n.diagLogMissing;
      case _LogTailState.unreadable:
        return l10n.diagLogUnreadable;
      case _LogTailState.ok:
      case _LogTailState.empty:
        break;
    }
    if (bridge.tail.isEmpty) return l10n.diagStartupNoRecords;
    final lines = bridge.tail
        .split('\n')
        .where((line) => line.contains('[Startup]'))
        .toList(growable: false);
    if (lines.isEmpty) return l10n.diagStartupNoRecords;
    return lines.join('\n');
  }

  Future<String> _audioInputBody(
    Future<AudioInputStatus> Function() reader,
    AppLocalizations l10n,
  ) async {
    AudioInputStatus status;
    try {
      status = await reader().timeout(const Duration(seconds: 2));
    } catch (_) {
      return l10n.diagAudioSnapshotUnavailable;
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
