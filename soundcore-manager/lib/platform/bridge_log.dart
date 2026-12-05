import 'dart:convert';
import 'dart:io';

/// Number of trailing log lines the settings action copies.
const int bridgeLogTailLines = 50;

/// Reads at most [maxBytes] from the end of [file] and returns the last
/// [lines] non-empty-terminated lines. Missing/empty files return `''`.
///
/// The bridge log is capped at 1 MB by [BridgeService], but the tail reader
/// still seeks so a rotated or manually grown file cannot block the UI thread
/// with a full read. A multi-byte UTF-8 sequence may be cut at the window
/// edge; `allowMalformed` keeps the earlier lines readable, and the partial
/// first line is dropped.
Future<String> readBridgeLogTail(
  File file, {
  int lines = bridgeLogTailLines,
  int maxBytes = 64 * 1024,
}) async {
  if (lines <= 0 || !await file.exists()) return '';
  final length = await file.length();
  if (length == 0) return '';
  final start = length > maxBytes ? length - maxBytes : 0;
  final raf = await file.open();
  try {
    await raf.setPosition(start);
    final bytes = await raf.read(length - start);
    var text = utf8.decode(bytes, allowMalformed: true);
    if (start > 0) {
      final firstNewline = text.indexOf('\n');
      if (firstNewline < 0) return '';
      text = text.substring(firstNewline + 1);
    }
    final all = text.split('\n');
    while (all.isNotEmpty && all.last.isEmpty) {
      all.removeLast();
    }
    if (all.length <= lines) return all.join('\n');
    return all.sublist(all.length - lines).join('\n');
  } finally {
    await raf.close();
  }
}
