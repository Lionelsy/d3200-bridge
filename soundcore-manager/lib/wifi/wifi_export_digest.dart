import 'dart:io';
import 'dart:typed_data';

/// Lower-case hexadecimal length of the content digest produced by the
/// functions in this library.
const int wifiExportContentDigestHexLength = 32;

// Two independent 64-bit FNV-1a lanes with distinct seeds and a per-byte
// rotation on the second lane. One 64-bit lane collides too easily for a
// "has the target changed since the journal was written" proof after a crash
// between rename and journal update; 128 bits make that proof practical.
const int _prime = 0x100000001b3;
const int _seedA = 0xcbf29ce484222325;
const int _seedB = 0x84222325cbf29ce4;

class _ContentDigestState {
  int _laneA = _seedA;
  int _laneB = _seedB;
  int _length = 0;

  void addRange(List<int> bytes, int start, int end) {
    for (var i = start; i < end; i++) {
      _mix(bytes[i] & 0xff);
    }
  }

  void addAll(List<int> bytes) => addRange(bytes, 0, bytes.length);

  void _mix(int byte) {
    _laneA = (_laneA ^ byte) * _prime;
    _laneB = (_laneB ^ (byte + 0x9e3779b9)) * _prime;
    _laneB = (_laneB << 27) | (_laneB >>> 37);
    _length++;
  }

  String finish() {
    // Mix in the total length so truncating or appending zero bytes cannot
    // collide with the original content.
    var remaining = _length;
    for (var i = 0; i < 8; i++) {
      _mix(remaining & 0xff);
      remaining = remaining >>> 8;
    }
    final a = _laneA;
    final b = _laneB;
    return <String>[
      _word(a >>> 32),
      _word(a),
      _word(b >>> 32),
      _word(b),
    ].join();
  }

  static String _word(int value) =>
      (value & 0xffffffff).toRadixString(16).padLeft(8, '0');
}

/// Deterministic 128-bit content digest of [bytes] as 32 lower-case hex chars.
String wifiExportContentDigestOfBytes(List<int> bytes) {
  final state = _ContentDigestState();
  state.addAll(bytes);
  return state.finish();
}

/// Deterministic 128-bit content digest of the full contents of [file].
Future<String> wifiExportContentDigest(File file) async {
  final state = _ContentDigestState();
  final handle = await file.open();
  try {
    final chunk = Uint8List(64 * 1024);
    while (true) {
      final read = await handle.readInto(chunk);
      if (read <= 0) break;
      state.addRange(chunk, 0, read);
    }
  } finally {
    await handle.close();
  }
  return state.finish();
}

/// Convenience wrapper of [wifiExportContentDigest] for a path.
Future<String> wifiExportContentDigestOfPath(String path) =>
    wifiExportContentDigest(File(path));
