// Frozen golden tests for the Ogg Opus container writer.
//
// The `_legacy*` helpers below are a frozen copy of the original whole-file
// muxer. They are an oracle only: never update them to match the production
// implementation. Every fixture must keep producing byte-identical output so
// existing sidecars, exports and playback stay compatible.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:flutter_test/flutter_test.dart';

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('ogg_opus_golden_');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

Uint8List _bytes(int length, [int fill = 0x42]) {
  final out = Uint8List(length);
  if (length > 0) out.fillRange(0, length, fill);
  return out;
}

Uint8List _zeroTail321() {
  final out = _bytes(321);
  out.fillRange(160, 321, 0);
  return out;
}

class _GoldenCase {
  const _GoldenCase(
    this.name,
    this.raw,
    this.oggLength,
    this.pageCount,
    this.lastGranule,
    this.ieeeCrc,
  );

  final String name;
  final Uint8List raw;
  final int oggLength;
  final int pageCount;
  final int lastGranule;
  final int ieeeCrc;
}

List<_GoldenCase> _goldenCases() => [
  _GoldenCase('one1', _bytes(1), 133, 3, 960, 0x536f6f71),
  _GoldenCase('one159', _bytes(159), 291, 3, 960, 0xe9752e62),
  _GoldenCase('one160', _bytes(160), 292, 3, 960, 0xafd4b23d),
  _GoldenCase('tail161', _bytes(161), 294, 3, 1920, 0xe6c04062),
  _GoldenCase('ten160', _bytes(1600), 1741, 3, 9600, 0x0cce56be),
  _GoldenCase('frames49', _bytes(49 * 160), 8020, 3, 47040, 0x581c5765),
  _GoldenCase('frames50', _bytes(50 * 160), 8181, 3, 48000, 0x3bbf7f8f),
  _GoldenCase('frames51', _bytes(51 * 160), 8369, 4, 48960, 0x02851c09),
  _GoldenCase(
    'frames100',
    _bytes(100 * 160),
    16258,
    4,
    96000,
    0xad6c6684,
  ),
  _GoldenCase('zeroFrame160', _bytes(160, 0), 133, 3, 960, 0xaba5eac3),
  _GoldenCase('zeroTail321', _zeroTail321(), 296, 3, 2880, 0x0297180d),
  _GoldenCase(
    'frames5000',
    _bytes(5000 * 160),
    807804,
    102,
    4800000,
    0x42a23067,
  ),
];

/// Frozen copy of the pre-streaming muxer.
Uint8List _legacyMuxRawFrames(Uint8List raw) {
  if (raw.isEmpty) {
    throw StateError('无音频数据');
  }
  final frames = <Uint8List>[];
  if (raw.length >= 160) {
    var o = 0;
    while (o + 160 <= raw.length) {
      frames.add(Uint8List.sublistView(raw, o, o + 160));
      o += 160;
    }
    if (o < raw.length) {
      frames.add(Uint8List.sublistView(raw, o));
    }
  } else {
    frames.add(raw);
  }

  const serial = 0x41524B52; // 'ARKR'
  final out = BytesBuilder(copy: false);
  var seq = 0;
  out.add(
    _legacyPage(
      packets: [_legacyOpusHead(channels: 1, sampleRate: 48000)],
      serial: serial,
      sequence: seq++,
      granule: 0,
      bos: true,
    ),
  );
  out.add(
    _legacyPage(
      packets: [_legacyOpusTags()],
      serial: serial,
      sequence: seq++,
      granule: 0,
    ),
  );

  var granule = 0;
  const perPage = 50;
  for (var i = 0; i < frames.length; i += perPage) {
    final batch = frames.sublist(
      i,
      i + perPage > frames.length ? frames.length : i + perPage,
    );
    final packets = batch.map(_legacyTrimTrailingZeros).toList();
    granule += 960 * packets.length;
    final eos = i + perPage >= frames.length;
    out.add(
      _legacyPage(
        packets: packets,
        serial: serial,
        sequence: seq++,
        granule: granule,
        eos: eos,
      ),
    );
  }
  return out.toBytes();
}

Uint8List _legacyTrimTrailingZeros(Uint8List f) {
  var n = f.length;
  while (n > 1 && f[n - 1] == 0) {
    n--;
  }
  return n == f.length ? f : Uint8List.sublistView(f, 0, n);
}

Uint8List _legacyOpusHead({
  required int channels,
  required int sampleRate,
}) {
  final b = BytesBuilder(copy: false);
  b.add(_legacyAscii('OpusHead'));
  b.addByte(1);
  b.addByte(channels);
  b.add(_legacyU16le(3840));
  b.add(_legacyU32le(sampleRate));
  b.add(_legacyU16le(0));
  b.addByte(0);
  return b.toBytes();
}

Uint8List _legacyOpusTags() {
  final b = BytesBuilder(copy: false);
  b.add(_legacyAscii('OpusTags'));
  final vendor = _legacyAscii('AnkerRecorder');
  b.add(_legacyU32le(vendor.length));
  b.add(vendor);
  b.add(_legacyU32le(0));
  return b.toBytes();
}

Uint8List _legacyAscii(String s) => Uint8List.fromList(s.codeUnits);

Uint8List _legacyU16le(int v) =>
    Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);

Uint8List _legacyU32le(int v) => Uint8List.fromList([
  v & 0xFF,
  (v >> 8) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 24) & 0xFF,
]);

Uint8List _legacyU64le(int v) {
  final o = ByteData(8)..setUint64(0, v, Endian.little);
  return o.buffer.asUint8List();
}

Uint8List _legacyPage({
  required List<Uint8List> packets,
  required int serial,
  required int sequence,
  required int granule,
  bool bos = false,
  bool eos = false,
  bool cont = false,
}) {
  final segs = <int>[];
  final body = BytesBuilder(copy: false);
  for (final pkt in packets) {
    body.add(pkt);
    var n = pkt.length;
    while (n >= 255) {
      segs.add(255);
      n -= 255;
    }
    segs.add(n);
  }
  var headerType = 0;
  if (cont) headerType |= 0x01;
  if (bos) headerType |= 0x02;
  if (eos) headerType |= 0x04;

  final header = BytesBuilder(copy: false);
  header.add(_legacyAscii('OggS'));
  header.addByte(0);
  header.addByte(headerType);
  header.add(_legacyU64le(granule));
  header.add(_legacyU32le(serial));
  header.add(_legacyU32le(sequence));
  header.add(_legacyU32le(0));
  header.addByte(segs.length);
  header.add(Uint8List.fromList(segs));

  final page = BytesBuilder(copy: false)
    ..add(header.toBytes())
    ..add(body.toBytes());
  final bytes = Uint8List.fromList(page.toBytes());
  bytes[22] = 0;
  bytes[23] = 0;
  bytes[24] = 0;
  bytes[25] = 0;
  final crc = _legacyOggCrc(bytes);
  bytes[22] = crc & 0xFF;
  bytes[23] = (crc >> 8) & 0xFF;
  bytes[24] = (crc >> 16) & 0xFF;
  bytes[25] = (crc >> 24) & 0xFF;
  return bytes;
}

/// Ogg CRC-32 (poly 0x04C11DB7, non-reflected, init 0), bit-by-bit copy.
int _legacyOggCrc(Uint8List data) {
  var crc = 0;
  for (final byte in data) {
    crc ^= (byte & 0xFF) << 24;
    for (var i = 0; i < 8; i++) {
      if ((crc & 0x80000000) != 0) {
        crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF;
      } else {
        crc = (crc << 1) & 0xFFFFFFFF;
      }
    }
  }
  return crc;
}

/// Standard IEEE CRC-32, an independent fingerprint of the bytes (unrelated to
/// the Ogg page CRC above).
int _ieeeCrc32(Uint8List data) {
  var crc = 0xFFFFFFFF;
  for (final byte in data) {
    crc ^= byte & 0xFF;
    for (var i = 0; i < 8; i++) {
      if ((crc & 1) != 0) {
        crc = (crc >> 1) ^ 0xEDB88320;
      } else {
        crc >>= 1;
      }
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// Walks the page chain using the lacing table and requires every page to be
/// well formed up to an exact EOF.
({int pages, bool lastEos, int lastGranule}) _walkPages(Uint8List bytes) {
  var offset = 0;
  var pages = 0;
  var lastEos = false;
  var lastGranule = 0;
  final data = ByteData.sublistView(bytes);
  while (offset < bytes.length) {
    expect(
      offset + 27 <= bytes.length,
      isTrue,
      reason: 'truncated page header at $offset',
    );
    expect(
      bytes[offset] == 0x4F &&
          bytes[offset + 1] == 0x67 &&
          bytes[offset + 2] == 0x67 &&
          bytes[offset + 3] == 0x53,
      isTrue,
      reason: 'page $pages does not start with OggS at $offset',
    );
    final segments = bytes[offset + 26];
    final headerEnd = offset + 27 + segments;
    expect(
      headerEnd <= bytes.length,
      isTrue,
      reason: 'truncated lacing table on page $pages',
    );
    var bodyLength = 0;
    for (var s = 0; s < segments; s++) {
      bodyLength += bytes[offset + 27 + s];
    }
    final end = headerEnd + bodyLength;
    expect(
      end <= bytes.length,
      isTrue,
      reason: 'truncated page body on page $pages',
    );
    lastEos = (bytes[offset + 5] & 0x04) != 0;
    lastGranule = data.getUint64(offset + 6, Endian.little);
    pages++;
    offset = end;
  }
  return (pages: pages, lastEos: lastEos, lastGranule: lastGranule);
}

Future<bool> _makeFifo(String path) async {
  try {
    final result = await Process.run('mkfifo', [path]);
    return result.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Serves the two sequential readers `OggOpus.ensurePlayable` opens on a raw
/// FIFO from one persistent writer descriptor.
///
/// The first reader is the 12-byte header probe: it reads exactly [probeBytes]
/// bytes and closes. The second reader is the muxing isolate, which streams the
/// raw frames to EOF. A multi-process "write twice" producer has an inherent
/// race: the second writer can open while the probe reader is still open, pair
/// with the probe, and lose the payload, or the mux reader can attach to the
/// first writer and observe a truncated stream. Here the writer first sends
/// the 12-byte probe prefix, then streams [raw] in chunks no larger than
/// `PIPE_BUF` (512 bytes on macOS). A chunk write while no reader is attached
/// fails with `EPIPE` and is atomically rejected, so it is retried unchanged;
/// raw bytes accepted before the probe closed stay buffered in the pipe and
/// are read in order by the mux reader. The writer closes only after every raw
/// byte was accepted, so the mux reader sees EOF at the exact payload end.
const int _fifoProbeBytes = 12;
const int _fifoChunkBytes = 512; // PIPE_BUF on macOS (atomic pipe writes).
const int _fifoEpipeErrno = 32;

class _FifoProducer {
  _FifoProducer(this._fifo, this._raw);

  final File _fifo;
  final Uint8List _raw;
  bool _cancelled = false;
  bool _finished = false;

  bool get isFinished => _finished;

  void cancel() => _cancelled = true;

  Future<void> run() async {
    RandomAccessFile? writer;
    try {
      writer = await _fifo.open(mode: FileMode.writeOnly);
      if (_cancelled) return;
      await writer.writeFrom(Uint8List(_fifoProbeBytes));
      var offset = 0;
      while (offset < _raw.length && !_cancelled) {
        final end = min(offset + _fifoChunkBytes, _raw.length);
        try {
          await writer.writeFrom(Uint8List.sublistView(_raw, offset, end));
          offset = end;
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode != _fifoEpipeErrno) rethrow;
          // No reader is attached right now (the probe closed and the mux
          // reader has not opened yet): retry the same chunk unchanged.
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
    } finally {
      try {
        await writer?.close();
      } catch (_) {}
      _finished = true;
    }
  }
}

void main() {
  test('frozen legacy mux and current mux agree byte for byte', () {
    for (final c in _goldenCases()) {
      expect(
        OggOpus.muxRawFrames(c.raw),
        _legacyMuxRawFrames(c.raw),
        reason: c.name,
      );
    }
  });

  test('golden length, page chain and last page are unchanged', () {
    for (final c in _goldenCases()) {
      final ogg = OggOpus.muxRawFrames(c.raw);
      final walk = _walkPages(ogg);
      expect(ogg.length, c.oggLength, reason: '${c.name} length');
      expect(walk.pages, c.pageCount, reason: '${c.name} page count');
      expect(walk.lastEos, isTrue, reason: '${c.name} EOS');
      expect(walk.lastGranule, c.lastGranule, reason: '${c.name} granule');
      expect(_ieeeCrc32(ogg), c.ieeeCrc, reason: '${c.name} IEEE CRC-32');
    }
  });

  test('seeded odd lengths still match the frozen mux', () {
    final random = Random(20261215);
    final lengths = <int>[
      0,
      for (var i = 1; i < 32; i++) random.nextInt(20000) + 1,
    ];
    for (var i = 0; i < lengths.length; i++) {
      final length = lengths[i];
      final raw = Uint8List(length);
      for (var j = 0; j < length; j++) {
        raw[j] = random.nextInt(256);
      }
      if (i.isOdd && length > 0) {
        final zeros = 1 + random.nextInt(length);
        raw.fillRange(length - zeros, length, 0);
      }
      if (length == 0) {
        expect(
          () => OggOpus.muxRawFrames(raw),
          throwsA(
            isA<StateError>().having((e) => e.message, 'message', '无音频数据'),
          ),
          reason: 'zero-length raw input keeps its StateError',
        );
        continue;
      }
      expect(
        OggOpus.muxRawFrames(raw),
        _legacyMuxRawFrames(raw),
        reason: 'length=$length index=$i',
      );
    }
  });

  test('the streamed sidecar bytes equal the frozen mux', () async {
    final dir = _tempDir();
    final cases = {for (final c in _goldenCases()) c.name: c};
    for (final name in const [
      'one1',
      'tail161',
      'frames50',
      'frames51',
      'zeroTail321',
      'frames5000',
    ]) {
      final c = cases[name]!;
      final source = File('${dir.path}/$name.opus')
        ..writeAsBytesSync(c.raw);
      final playable = await OggOpus.ensurePlayable(source.path);
      expect(playable, '${dir.path}/$name.ogg', reason: name);
      expect(
        File(playable).readAsBytesSync(),
        _legacyMuxRawFrames(c.raw),
        reason: '$name streamed sidecar',
      );
    }

    final frames51 = cases['frames51']!;
    final exportSource = File('${dir.path}/export.opus')
      ..writeAsBytesSync(frames51.raw);
    final exportTarget = '${dir.path}/export.ogg';
    await OggOpus.writePlayableTo(exportSource.path, exportTarget);
    expect(
      File(exportTarget).readAsBytesSync(),
      _legacyMuxRawFrames(frames51.raw),
      reason: 'frames51 export',
    );
  });

  test('raw FIFO streams to EOF and muxes like the frozen oracle', () async {
    final dir = _tempDir();
    final fifo = File('${dir.path}/rec.opus');
    if (!await _makeFifo(fifo.path)) {
      markTestSkipped('mkfifo unavailable');
      return;
    }
    final raw = _bytes(1250 * 160 + 50);
    // The FIFO is served from one writer descriptor: 12 probe bytes, then the
    // raw frames in atomic PIPE_BUF chunks (see [_FifoProducer]).
    final producer = _FifoProducer(fifo, raw);
    Object? producerError;
    final feeding = producer.run().catchError((Object error) {
      producerError = error;
    });
    addTearDown(() async {
      producer.cancel();
      if (!producer.isFinished) {
        // Unblock a producer still waiting for its first reader after a failed
        // test; a completed producer leaves the FIFO without readers.
        unawaited(
          fifo.open(mode: FileMode.read).then<void>(
            (reader) => reader.close(),
            onError: (Object _) {},
          ),
        );
      }
      try {
        await feeding.timeout(const Duration(seconds: 3));
      } catch (_) {}
    });

    final result = await OggOpus.ensurePlayable(
      fifo.path,
    ).timeout(const Duration(seconds: 15));
    await feeding;
    expect(producerError, isNull);

    expect(result, '${dir.path}/rec.ogg');
    expect(
      File(result).readAsBytesSync(),
      _legacyMuxRawFrames(raw),
      reason: 'FIFO mux must carry short reads and frame the tail at EOF',
    );
  });

  test('source lock: the mux streams pages instead of reading the whole source',
      () {
    final source = File('lib/audio/ogg_opus.dart').readAsStringSync();
    expect(
      source,
      isNot(contains('readAsBytes(')),
      reason: 'the source is streamed in chunks, not loaded whole',
    );
    expect(source, contains('_packetsFromFile'));
    expect(source, contains('_crcTable'));
    expect(source, contains('compute(_muxRawOpusToTemp'));
  });
}
