import 'dart:convert';
import 'dart:io';

/// Number of trailing log lines the settings action copies.
const int bridgeLogTailLines = 50;

/// Reads the last [lines] lines from the end of [file].
///
/// Missing/empty files and non-positive [lines]/[maxBytes] return `''`.
/// The reader starts with a window of [maxBytes] and, when that window begins
/// inside a line and has no newline at all, expands backwards up to four times
/// [maxBytes] to find a line boundary. Only when the window contains a
/// newline is the incomplete first line dropped; a window that reaches the
/// scan limit without any newline is returned as-is (never empty) because it
/// is one very long line.
///
/// The bridge log is capped at 1 MB by [BridgeService], but the tail reader
/// still seeks so a rotated or manually grown file cannot block the UI thread
/// with a full read. A multi-byte UTF-8 sequence may be cut at the window
/// edge; `allowMalformed` keeps the earlier lines readable.
Future<String> readBridgeLogTail(
  File file, {
  int lines = bridgeLogTailLines,
  int maxBytes = 64 * 1024,
}) async {
  if (lines <= 0 || maxBytes <= 0 || !await file.exists()) return '';
  final length = await file.length();
  if (length == 0) return '';
  final scanLimit = maxBytes * 4;
  var window = maxBytes;
  final raf = await file.open();
  try {
    while (true) {
      final start = length > window ? length - window : 0;
      await raf.setPosition(start);
      final bytes = await raf.read(length - start);
      final text = utf8.decode(bytes, allowMalformed: true);
      if (start == 0) return _lastLines(text, lines);
      final firstNewline = text.indexOf('\n');
      if (firstNewline >= 0) {
        return _lastLines(text.substring(firstNewline + 1), lines);
      }
      if (window < scanLimit) {
        final doubled = window * 2;
        window = doubled > scanLimit ? scanLimit : doubled;
        continue;
      }
      return _lastLines(text, lines);
    }
  } finally {
    await raf.close();
  }
}

String _lastLines(String text, int lines) {
  final all = text.split('\n');
  while (all.isNotEmpty && all.last.isEmpty) {
    all.removeLast();
  }
  if (all.length <= lines) return all.join('\n');
  return all.sublist(all.length - lines).join('\n');
}
