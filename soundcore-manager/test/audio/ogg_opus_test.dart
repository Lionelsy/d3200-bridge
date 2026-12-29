import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:flutter_test/flutter_test.dart';

/// 旁车合同（2026-11 硬化后）：
///
/// - 复用只认“比源新 + 结构完整 + 普通源帧数匹配”；
///   65 B / 100 B 之类的任意字节旧旁车一律重建（本文件末尾有反转锁）。
/// - 重建走 `_reserveTemp` → `compute(_muxRawOpusToTemp)` → 结构复核 →
///   `rename`，写一半/截断/只有头页的旁车永远不会被当成可播放文件。
/// - `isCompleteOgg` 的三段校验：首页 `OggS` + `OpusHead`、尾页 EOS 且
///   granule > 0、该页按 lacing table 的终点精确等于 fileLength。
/// - `.opus.bin` 是设备密文：按文件名拒绝，不生成 `<name>.opus.bin.ogg`。
///
/// 运行时没有可注入的 isolate seam（mux 在 `compute` 里硬编码），
/// “长录音 mux 不在 UI isolate”只能用源码锁 + 长录音行为测试固定；
/// 见 `长录音 mux 与 isolate 锁` 组。

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('ogg_opus_test_');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

List<String> _names(Directory dir) =>
    dir
        .listSync()
        .map((e) => e.path.split(Platform.pathSeparator).last)
        .toList()
      ..sort();

Uint8List _bytes(int length, [int fill = 0x42]) {
  final out = Uint8List(length);
  if (length > 0) out.fillRange(0, length, fill);
  return out;
}

/// Non-zero raw frames: [OggOpus.muxRawFrames] trims trailing zeros, so a
/// non-zero fill keeps every packet at the full 160 bytes and makes the
/// expected bytes deterministic. A different [fill] yields a different Ogg
/// with the same frame count.
Uint8List _rawFrames(int frames, {int fill = 0x42}) =>
    _bytes(frames * OggOpus.frameSize, fill);

Uint8List _muxed(int frames, {int fill = 0x42}) =>
    OggOpus.muxRawFrames(_rawFrames(frames, fill: fill));

const _headProbeBytes = 64; // mirrors OggOpus._oggHeadProbeBytes
const _tailProbeBytes = 64 * 1024 + 27; // mirrors OggOpus._oggTailProbeBytes

/// The same head/tail windows production reads before trusting a sidecar.
({Uint8List head, Uint8List tail}) _probes(Uint8List bytes) {
  final headEnd = math.min(_headProbeBytes, bytes.length);
  final tailStart = math.max(0, bytes.length - _tailProbeBytes);
  return (
    head: Uint8List.fromList(bytes.sublist(0, headEnd)),
    tail: Uint8List.fromList(bytes.sublist(tailStart)),
  );
}

bool _isComplete(Uint8List bytes) {
  final probes = _probes(bytes);
  return OggOpus.isCompleteOgg(
    head: probes.head,
    tail: probes.tail,
    fileLength: bytes.length,
  );
}

bool _startsWithOggS(Uint8List bytes, int offset) =>
    offset >= 0 &&
    offset + 4 <= bytes.length &&
    bytes[offset] == 0x4F &&
    bytes[offset + 1] == 0x67 &&
    bytes[offset + 2] == 0x67 &&
    bytes[offset + 3] == 0x53;

List<int> _pageStarts(Uint8List bytes) {
  final starts = <int>[];
  for (var i = 0; i + 27 <= bytes.length; i++) {
    if (_startsWithOggS(bytes, i)) starts.add(i);
  }
  return starts;
}

int _pageEndAt(Uint8List bytes, int start) {
  final segments = bytes[start + 26];
  var bodyLength = 0;
  for (var s = 0; s < segments; s++) {
    bodyLength += bytes[start + 27 + s];
  }
  return start + 27 + segments + bodyLength;
}

/// The last page whose lacing table ends exactly at EOF.
int _lastPageStart(Uint8List bytes) {
  for (final start in _pageStarts(bytes).reversed) {
    if (_pageEndAt(bytes, start) == bytes.length) return start;
  }
  throw StateError('no Ogg page ends at EOF');
}

int _lastPageGranule(Uint8List bytes) {
  final start = _lastPageStart(bytes);
  return ByteData.sublistView(bytes).getUint64(start + 6, Endian.little);
}

Uint8List _copy(Uint8List bytes) => Uint8List.fromList(bytes);

List<int> _wavHeader12() => [
  ...'RIFF'.codeUnits,
  0,
  0,
  0,
  0,
  ...'WAVE'.codeUnits,
];

Future<bool> _makeFifo(String path) async {
  try {
    final result = await Process.run('mkfifo', [path]);
    return result.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Feeds [headPath]'s bytes into [fifoPath], then keeps the write end open for
/// 30 s so a reader that waits for EOF blocks while a header-only reader does
/// not. Returns the writer process; teardown SIGKILLs it.
Future<Process> _holdFifoOpen(String fifoPath, String headPath) async {
  final process = await Process.start('sh', [
    '-c',
    r'exec 3>"$2"; cat "$1" >&3; exec sleep 30',
    'sh',
    headPath,
    fifoPath,
  ]);
  addTearDown(() {
    // SIGTERM (Process.kill's default) is not reliable for a stopped child;
    // SIGKILL also closes fd 3, releasing the FIFO.
    Process.killPid(process.pid, ProcessSignal.sigkill);
  });
  return process;
}

void main() {
  test('recognizes a standard WAV header', () {
    final header = Uint8List(44);
    header.setAll(0, 'RIFF'.codeUnits);
    header.setAll(8, 'WAVE'.codeUnits);
    expect(OggOpus.isWav(header), isTrue);
  });

  test('mux raw 160-byte frames yields OggS', () {
    final frames = 10;
    final raw = Uint8List(frames * OggOpus.frameSize);
    // Non-zero payload so frames are not trimmed to empty.
    for (var i = 0; i < frames; i++) {
      final o = i * OggOpus.frameSize;
      raw[o] = 0xbc;
      for (var j = 1; j < OggOpus.frameSize; j++) {
        raw[o + j] = (j * 17 + i) & 0xFF;
      }
    }
    final ogg = OggOpus.muxRawFrames(raw);
    expect(OggOpus.isOgg(ogg), isTrue);
    expect(ogg.length, greaterThan(200));
  });

  test('ensurePlayable muxes a synthetic raw export into a complete sidecar', () async {
    final dir = _tempDir();
    const frames = 10;
    final raw = _rawFrames(frames);
    final src = File('${dir.path}/take.opus')..writeAsBytesSync(raw);
    final before = src.readAsBytesSync();
    final playable = await OggOpus.ensurePlayable(src.path);
    expect(playable, '${dir.path}/take.ogg');
    final bytes = File(playable).readAsBytesSync();
    expect(OggOpus.isOgg(bytes), isTrue);
    expect(bytes.length, greaterThan(1000));
    expect(bytes, equals(OggOpus.muxRawFrames(raw)));
    expect(_isComplete(bytes), isTrue);
    expect(_lastPageGranule(bytes), frames * OggOpus.samplesPerFrame);
    expect(src.readAsBytesSync(), before);
    expect(src.lengthSync(), raw.length);
    final sidecar = File(playable);
    final sentinel = DateTime.now().add(const Duration(minutes: 7));
    sidecar.setLastModifiedSync(sentinel);
    expect(await OggOpus.ensurePlayable(src.path), sidecar.path);
    expect(sidecar.statSync().modified, sentinel);
    expect(sidecar.readAsBytesSync(), bytes);
  });

  group('ensurePlayable', () {
    test('WAV file is returned as-is, unchanged, without a sidecar', () async {
      final dir = _tempDir();
      final src = File('${dir.path}/take.wav');
      final header = Uint8List(44);
      header.setAll(0, 'RIFF'.codeUnits);
      header.setAll(8, 'WAVE'.codeUnits);
      src.writeAsBytesSync(header);
      final before = src.readAsBytesSync();

      final result = await OggOpus.ensurePlayable(src.path);

      expect(result, src.path);
      expect(_names(dir), ['take.wav']);
      expect(src.readAsBytesSync(), before);
    });

    test('12-byte WAV prefix is enough to classify as WAV', () async {
      final dir = _tempDir();
      final src = File('${dir.path}/head12.wav')
        ..writeAsBytesSync(_wavHeader12());

      final result = await OggOpus.ensurePlayable(src.path);

      expect(result, src.path);
      expect(_names(dir), ['head12.wav']);
    });

    test('4-byte OggS prefix is enough to classify as Ogg', () async {
      final dir = _tempDir();
      final payload = _bytes(100, 0x5A);
      payload.setAll(0, 'OggS'.codeUnits);
      final src = File('${dir.path}/take.ogg')..writeAsBytesSync(payload);

      final result = await OggOpus.ensurePlayable(src.path);

      expect(result, src.path);
      expect(_names(dir), ['take.ogg']);
    });

    test('just-below-container prefixes are muxed into a sidecar', () async {
      final dir = _tempDir();
      final cases = <String, List<int>>{
        'ogg3': [...'Ogg'.codeUnits],
        'riff4': [...'RIFF'.codeUnits],
        'riff11': [...'RIFF'.codeUnits, 0, 0, 0, 0, ...'WAV'.codeUnits],
      };
      for (final entry in cases.entries) {
        final src = File('${dir.path}/${entry.key}.bin')
          ..writeAsBytesSync(entry.value);

        final result = await OggOpus.ensurePlayable(src.path);

        expect(result, '${src.path}.ogg', reason: entry.key);
        final ogg = File(result).readAsBytesSync();
        expect(OggOpus.isOgg(ogg), isTrue, reason: entry.key);
        expect(ogg.length, greaterThan(64), reason: entry.key);
      }
    });

    test('raw sizes around frameSize are all muxed', () async {
      final dir = _tempDir();
      for (final size in [1, 159, 160, 161]) {
        final src = File('${dir.path}/raw_$size.opus')
          ..writeAsBytesSync(_bytes(size));

        final result = await OggOpus.ensurePlayable(src.path);

        expect(result, '${dir.path}/raw_$size.ogg', reason: 'size=$size');
        final ogg = File(result).readAsBytesSync();
        expect(OggOpus.isOgg(ogg), isTrue, reason: 'size=$size');
        expect(ogg.length, greaterThan(64), reason: 'size=$size');
      }
    });

    test('missing path keeps the StateError text', () async {
      final dir = _tempDir();
      final missing = '${dir.path}/missing.bin';

      await expectLater(
        OggOpus.ensurePlayable(missing),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            '文件不存在：$missing',
          ),
        ),
      );
    });

    test('empty file keeps the StateError text', () async {
      final dir = _tempDir();
      final empty = File('${dir.path}/empty.bin')..writeAsBytesSync(const []);

      await expectLater(
        OggOpus.ensurePlayable(empty.path),
        throwsA(isA<StateError>().having((e) => e.message, 'message', '文件为空')),
      );
      expect(_names(dir), ['empty.bin']);
    });

    test('muxRawFrames rejects empty input with the StateError text', () {
      expect(
        () => OggOpus.muxRawFrames(Uint8List(0)),
        throwsA(isA<StateError>().having((e) => e.message, 'message', '无音频数据')),
      );
    });

    test(
      'sidecar naming: .opus is replaced, other suffixes are appended',
      () async {
        final dir = _tempDir();
        final opus = File('${dir.path}/x.opus')..writeAsBytesSync(_bytes(320));

        final opusResult = await OggOpus.ensurePlayable(opus.path);

        expect(opusResult, '${dir.path}/x.ogg');
        expect(File(opusResult).existsSync(), isTrue);
        expect(OggOpus.isOgg(File(opusResult).readAsBytesSync()), isTrue);
        expect(File(opusResult).lengthSync(), greaterThan(64));
        expect(File('${opus.path}.ogg').existsSync(), isFalse);

        final bin = File('${dir.path}/y.bin')..writeAsBytesSync(_bytes(320));

        final binResult = await OggOpus.ensurePlayable(bin.path);

        expect(binResult, '${bin.path}.ogg');
        expect(OggOpus.isOgg(File(binResult).readAsBytesSync()), isTrue);
        expect(File(binResult).lengthSync(), greaterThan(64));
      },
    );

    test('FIFO with a WAV prefix returns without reading to EOF', () async {
      final dir = _tempDir();
      final fifo = File('${dir.path}/rec.wav');
      if (!await _makeFifo(fifo.path)) {
        markTestSkipped('mkfifo unavailable');
        return;
      }
      final head = File('${dir.path}/head.bin')
        ..writeAsBytesSync(_wavHeader12());
      await _holdFifoOpen(fifo.path, head.path);

      final result = await OggOpus.ensurePlayable(fifo.path)
          .timeout(const Duration(seconds: 3));

      expect(result, fifo.path);
    });

    test('FIFO with a complete fresh sidecar returns the sidecar without '
        'reading to EOF', () async {
      final dir = _tempDir();
      final fifo = File('${dir.path}/rec.opus');
      if (!await _makeFifo(fifo.path)) {
        markTestSkipped('mkfifo unavailable');
        return;
      }
      // The FIFO has no usable size, but the sidecar must still be
      // structurally complete: a 100-byte filler is no longer reusable.
      final sidecarBytes = OggOpus.muxRawFrames(_bytes(320));
      expect(_isComplete(sidecarBytes), isTrue);
      final sidecar = File('${dir.path}/rec.ogg')
        ..writeAsBytesSync(sidecarBytes);
      // Unlike the FIFO (mtime = creation time), this is clearly newer.
      sidecar.setLastModifiedSync(DateTime.now().add(const Duration(hours: 1)));
      final head = File('${dir.path}/head.bin')..writeAsBytesSync(_bytes(12));
      await _holdFifoOpen(fifo.path, head.path);

      final result = await OggOpus.ensurePlayable(fifo.path)
          .timeout(const Duration(seconds: 3));

      expect(result, sidecar.path);
      expect(sidecar.readAsBytesSync(), sidecarBytes);
    });
  });

  // ② OggS 头 / EOS 尾 / 页终点 == fileLength。
  // 校验的是容器完整性，不证明 Opus payload 可解码；截断、头页-only、
  // payload 里碰巧出现 OggS 都不能通过。
  group('isCompleteOgg：OggS 头 / EOS 尾 / 页终点 == fileLength', () {
    test('accepts a freshly muxed sidecar and reports its frame granule', () {
      final valid = _muxed(4);

      expect(_isComplete(valid), isTrue);
      expect(_lastPageGranule(valid), 4 * OggOpus.samplesPerFrame);
    });

    test('rejects a header that does not start with OggS', () {
      final broken = _copy(_muxed(4))..[0] = 0x58; // 'X'

      expect(_isComplete(broken), isFalse);
    });

    test('rejects a first page whose body is not OpusHead', () {
      final broken = _copy(_muxed(4));
      final bodyStart = 27 + broken[26];
      expect(
        String.fromCharCodes(broken.sublist(bodyStart, bodyStart + 8)),
        'OpusHead',
      );

      broken[bodyStart] = 0x58; // 'O' -> 'X'

      expect(_isComplete(broken), isFalse);
    });

    test('rejects a head shorter than the 36-byte minimum', () {
      final valid = _muxed(4);
      final probes = _probes(valid);

      expect(
        OggOpus.isCompleteOgg(
          head: Uint8List.fromList(probes.head.sublist(0, 35)),
          tail: probes.tail,
          fileLength: valid.length,
        ),
        isFalse,
      );
    });

    test('rejects header-only pages (no EOS page)', () {
      final valid = _muxed(4);
      final headerOnly = Uint8List.fromList(
        valid.sublist(0, _lastPageStart(valid)),
      );

      expect(_isComplete(headerOnly), isFalse);
    });

    test('rejects a last page without the EOS flag', () {
      final broken = _copy(_muxed(4));
      final last = _lastPageStart(broken);

      broken[last + 5] = broken[last + 5] & ~0x04;

      expect(_isComplete(broken), isFalse);
    });

    test('rejects a zero granule on the last page', () {
      final broken = _copy(_muxed(4));
      final last = _lastPageStart(broken);

      broken.fillRange(last + 6, last + 14, 0);

      expect(_isComplete(broken), isFalse);
    });

    // `head`/`tail` must be the real head/last-min(fileLength, window) bytes;
    // the off-by-one checks below therefore use real bytes rather than a
    // `fileLength ± 1` claim over the same window (which would only shift the
    // tail's base offset).
    test('rejects a file whose last page ends one byte before EOF (appended '
        'byte)', () {
      final appended = Uint8List.fromList([..._muxed(4), 0x00]);

      expect(_isComplete(appended), isFalse);
    });

    test('rejects a file whose last page ends one byte after EOF (truncated '
        'byte)', () {
      final valid = _muxed(4);
      final truncated = Uint8List.fromList(valid.sublist(0, valid.length - 1));

      expect(_isComplete(truncated), isFalse);
    });

    test('rejects a tail shorter than one page header', () {
      final valid = _muxed(4);
      final probes = _probes(valid);

      expect(
        OggOpus.isCompleteOgg(
          head: probes.head,
          tail: Uint8List.fromList(valid.sublist(valid.length - 20)),
          fileLength: valid.length,
        ),
        isFalse,
      );
    });

    test('rejects a zero file-length claim', () {
      final valid = _muxed(4);
      final probes = _probes(valid);

      expect(
        OggOpus.isCompleteOgg(
          head: probes.head,
          tail: probes.tail,
          fileLength: 0,
        ),
        isFalse,
      );
    });

    test(
      'payload bytes spelling OggS do not certify a truncated last page',
      () {
        final raw = _rawFrames(4);
        // 'OggS' 作为普通 payload 出现在最后一页正文里；整页完整时页终点仍由
        // 真正的 EOS 页决定，截断后这个假候选不能把文件“救活”。
        raw.setAll(raw.length - OggOpus.frameSize, 'OggS'.codeUnits);
        final valid = OggOpus.muxRawFrames(raw);
        expect(_isComplete(valid), isTrue);

        final truncated = Uint8List.fromList(
          valid.sublist(0, valid.length - 1),
        );

        expect(_isComplete(truncated), isFalse);
      },
    );
  });

  // ① 写一半 / 截断的旁车不复用；重建结果必须是完整的、与源帧数一致的 Ogg。
  // ⑥ 旧断言的反转：历史上“比源新且 >64 B”就复用（65 B 也复用），现在
  // 结构不完整一律重建。
  group('旁车复用只认结构完整（写一半/截断一律重建）', () {
    test(
      'a half-written or truncated sidecar is rebuilt, never reused',
      () async {
        final dir = _tempDir();
        final raw = _rawFrames(4);
        final src = File('${dir.path}/take.opus')..writeAsBytesSync(raw);
        final valid = OggOpus.muxRawFrames(raw);
        final variants = <String, Uint8List>{
          'cut in half': Uint8List.fromList(
            valid.sublist(0, valid.length ~/ 2),
          ),
          'last page truncated': Uint8List.fromList(
            valid.sublist(0, valid.length - 7),
          ),
          'header pages only': Uint8List.fromList(
            valid.sublist(0, _lastPageStart(valid)),
          ),
        };

        for (final entry in variants.entries) {
          final sidecar = File('${dir.path}/take.ogg')
            ..writeAsBytesSync(entry.value);
          // Newer than the source: only the structural check can reject it.
          sidecar.setLastModifiedSync(
            DateTime.now().add(const Duration(minutes: 5)),
          );
          expect(_isComplete(entry.value), isFalse, reason: entry.key);

          expect(
            await OggOpus.ensurePlayable(src.path),
            sidecar.path,
            reason: entry.key,
          );

          final rebuilt = sidecar.readAsBytesSync();
          expect(rebuilt, equals(valid), reason: entry.key);
          expect(_isComplete(rebuilt), isTrue, reason: entry.key);
          expect(_names(dir), ['take.ogg', 'take.opus'], reason: entry.key);
        }
      },
    );

    test(
      'a complete newer sidecar with matching frame count is reused verbatim',
      () async {
        final dir = _tempDir();
        final raw = _rawFrames(4);
        final src = File('${dir.path}/take.opus')..writeAsBytesSync(raw);
        // Same frame count, different payload: the reuse contract is
        // newer + complete + granule matches frames, not byte identity.
        final sidecarBytes = _muxed(4, fill: 0x24);
        expect(_isComplete(sidecarBytes), isTrue);
        final sidecar = File('${dir.path}/take.ogg')
          ..writeAsBytesSync(sidecarBytes);
        sidecar.setLastModifiedSync(
          DateTime.now().add(const Duration(minutes: 5)),
        );

        expect(await OggOpus.ensurePlayable(src.path), sidecar.path);

        expect(sidecar.readAsBytesSync(), equals(sidecarBytes));
        expect(sidecar.readAsBytesSync(), isNot(equals(_muxed(4))));
      },
    );

    test('the old 65 B / 100 B arbitrary-byte sidecars are rebuilt '
        '(assertion reversed)', () async {
      for (final size in [65, 100]) {
        final dir = _tempDir();
        final raw = _rawFrames(4);
        final src = File('${dir.path}/take.opus')..writeAsBytesSync(raw);
        final sidecar = File('${dir.path}/take.ogg')
          ..writeAsBytesSync(_bytes(size, 0xCC));
        sidecar.setLastModifiedSync(
          DateTime.now().add(const Duration(minutes: 5)),
        );

        expect(
          await OggOpus.ensurePlayable(src.path),
          sidecar.path,
          reason: 'size=$size',
        );

        final rebuilt = sidecar.readAsBytesSync();
        expect(
          rebuilt,
          equals(OggOpus.muxRawFrames(raw)),
          reason: 'size=$size',
        );
        expect(rebuilt.length, greaterThan(size), reason: 'size=$size');
        expect(_names(dir), ['take.ogg', 'take.opus'], reason: 'size=$size');
      }
    });
  });

  // ③ 源 .opus 的 mtime / size 变化必须让旁车失效；size 路径靠 granule
  // 帧数比较，即使旁车 mtime 仍然更新也一样重建。
  group('源 .opus 变化触发重建（mtime / size）', () {
    test('a source newer than the sidecar is rebuilt even when bytes are '
        'unchanged', () async {
      final dir = _tempDir();
      final raw = _rawFrames(4);
      final src = File('${dir.path}/take.opus')..writeAsBytesSync(raw);
      final stale = _muxed(4, fill: 0x24);
      expect(_isComplete(stale), isTrue);
      final sidecar = File('${dir.path}/take.ogg')..writeAsBytesSync(stale);
      sidecar.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 2)),
      );
      src.setLastModifiedSync(DateTime.now());
      // The sidecar is structurally valid; only mtime can invalidate it.
      expect(
        src.statSync().modified.isAfter(sidecar.statSync().modified),
        isTrue,
      );

      expect(await OggOpus.ensurePlayable(src.path), sidecar.path);

      final rebuilt = sidecar.readAsBytesSync();
      expect(rebuilt, equals(_muxed(4)));
      expect(rebuilt, isNot(equals(stale)));
    });

    test(
      'an appended source rebuilds even though the sidecar is newer',
      () async {
        final dir = _tempDir();
        final src = File('${dir.path}/take.opus')
          ..writeAsBytesSync(_rawFrames(4));
        final sidecar = File('${dir.path}/take.ogg')
          ..writeAsBytesSync(_muxed(4));
        sidecar.setLastModifiedSync(
          DateTime.now().add(const Duration(hours: 1)),
        );

        // 4 frames -> 6 frames; the sidecar stays newer than the source, so
        // only the granule/frame-count check can detect the append.
        final grown = _rawFrames(6);
        src.writeAsBytesSync(grown);
        src.setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 30)),
        );
        // Preconditions: the sidecar is complete and still newer.
        expect(
          sidecar.statSync().modified.isAfter(src.statSync().modified),
          isTrue,
        );
        expect(_isComplete(sidecar.readAsBytesSync()), isTrue);

        expect(await OggOpus.ensurePlayable(src.path), sidecar.path);

        final rebuilt = sidecar.readAsBytesSync();
        expect(rebuilt, equals(OggOpus.muxRawFrames(grown)));
        expect(_lastPageGranule(rebuilt), 6 * OggOpus.samplesPerFrame);

        // Idempotence: the next call reuses the just-rebuilt sidecar.
        final sentinel = DateTime.now().add(const Duration(minutes: 7));
        sidecar.setLastModifiedSync(sentinel);
        expect(await OggOpus.ensurePlayable(src.path), sidecar.path);
        expect(sidecar.statSync().modified, sentinel);
      },
    );

    test(
      'a truncated source rebuilds even though the sidecar is newer',
      () async {
        final dir = _tempDir();
        final src = File('${dir.path}/take.opus')
          ..writeAsBytesSync(_rawFrames(4));
        final sidecar = File('${dir.path}/take.ogg')
          ..writeAsBytesSync(_muxed(4));
        sidecar.setLastModifiedSync(
          DateTime.now().add(const Duration(hours: 1)),
        );

        final shortened = _rawFrames(2);
        src.writeAsBytesSync(shortened);
        src.setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 30)),
        );
        expect(
          sidecar.statSync().modified.isAfter(src.statSync().modified),
          isTrue,
        );
        expect(_isComplete(sidecar.readAsBytesSync()), isTrue);

        expect(await OggOpus.ensurePlayable(src.path), sidecar.path);

        final rebuilt = sidecar.readAsBytesSync();
        expect(rebuilt, equals(OggOpus.muxRawFrames(shortened)));
        expect(_lastPageGranule(rebuilt), 2 * OggOpus.samplesPerFrame);
      },
    );

    test('a non-frame-aligned source is not rebuilt on every call', () async {
      final dir = _tempDir();
      // 641 B = 4 full frames + 1-byte tail. The muxed granule counts the
      // partial frame, so ceil(641 / 160) == granule / 960 and the sidecar
      // must be reusable on the next call.
      final src = File('${dir.path}/take.opus')..writeAsBytesSync(_bytes(641));
      final sidecar = File('${dir.path}/take.ogg');

      expect(await OggOpus.ensurePlayable(src.path), sidecar.path);
      final first = sidecar.readAsBytesSync();

      final sentinel = DateTime.now().add(const Duration(minutes: 7));
      sidecar.setLastModifiedSync(sentinel);
      expect(await OggOpus.ensurePlayable(src.path), sidecar.path);

      expect(sidecar.readAsBytesSync(), first);
      expect(sidecar.statSync().modified, sentinel);
    });
  });

  // ④ .opus.bin 是设备密文：按文件名拒绝，不产生 .opus.bin.ogg，
  // 也不因为内容碰巧是合法 Ogg 而放行。
  group('.opus.bin（加密未解密）', () {
    Matcher refused() => throwsA(
      isA<StateError>().having((e) => e.message, 'message', '加密未解密，不可播放'),
    );

    test('ensurePlayable refuses .opus.bin and creates no sidecar', () async {
      final dir = _tempDir();
      final bin = File('${dir.path}/take.opus.bin')
        ..writeAsBytesSync(_bytes(320));

      await expectLater(OggOpus.ensurePlayable(bin.path), refused());

      expect(_names(dir), ['take.opus.bin']);
      expect(File('${bin.path}.ogg').existsSync(), isFalse);
      expect(File('${dir.path}/take.ogg').existsSync(), isFalse);
    });

    test(
      'an .opus.bin whose bytes are a valid Ogg is still refused by name',
      () async {
        final dir = _tempDir();
        final bin = File('${dir.path}/take.opus.bin')
          ..writeAsBytesSync(_muxed(1));

        await expectLater(OggOpus.ensurePlayable(bin.path), refused());

        expect(_names(dir), ['take.opus.bin']);
        expect(File('${bin.path}.ogg').existsSync(), isFalse);
      },
    );

    test('an empty .opus.bin is refused before the empty-file check', () async {
      final dir = _tempDir();
      final bin = File('${dir.path}/take.opus.bin')..writeAsBytesSync(const []);

      await expectLater(OggOpus.ensurePlayable(bin.path), refused());

      expect(_names(dir), ['take.opus.bin']);
    });

    test('an existing .opus.bin.ogg sidecar is not touched', () async {
      final dir = _tempDir();
      final bin = File('${dir.path}/take.opus.bin')
        ..writeAsBytesSync(_bytes(320));
      final sidecarBytes = _muxed(2);
      final sidecar = File('${bin.path}.ogg')..writeAsBytesSync(sidecarBytes);

      await expectLater(OggOpus.ensurePlayable(bin.path), refused());

      expect(sidecar.readAsBytesSync(), equals(sidecarBytes));
      expect(_names(dir), ['take.opus.bin', 'take.opus.bin.ogg']);
    });

    test(
      'writePlayableTo refuses .opus.bin and leaves no target or temp',
      () async {
        final dir = _tempDir();
        final bin = File('${dir.path}/take.opus.bin')
          ..writeAsBytesSync(_bytes(320));
        final target = '${dir.path}/export.ogg';

        await expectLater(
          OggOpus.writePlayableTo(bin.path, target),
          throwsA(
            isA<StateError>().having((e) => e.message, 'message', '加密文件无法导出'),
          ),
        );

        expect(_names(dir), ['take.opus.bin']);
        expect(File(target).existsSync(), isFalse);
      },
    );
  });

  // ⑤ 长录音 mux 必须走 compute()（worker isolate）；运行时没有可注入的
  // isolate seam，因此这里用“长录音行为 + 源码锁”两条确定性断言：
  // - 800 KB / 5000 帧的 take 能生成完整旁车，且 tail 扫描的 base > 0；
  // - 源码里 mux 只经 compute 调度，且 compute 先于 rename。
  group('长录音 mux 与 isolate 锁', () {
    test(
      'an 800 KB take is muxed to a structurally complete sidecar',
      () async {
        final dir = _tempDir();
        final raw = _rawFrames(5000);
        final src = File('${dir.path}/long.opus')..writeAsBytesSync(raw);

        final result = await OggOpus.ensurePlayable(src.path);

        expect(result, '${dir.path}/long.ogg');
        final sidecar = File(result);
        final bytes = sidecar.readAsBytesSync();
        expect(bytes, equals(OggOpus.muxRawFrames(raw)));
        // Larger than the 64 KiB tail window: exercises _lastOggPage's
        // `base = fileLength - tail.length` arithmetic, not just base == 0.
        expect(bytes.length, greaterThan(_tailProbeBytes));
        expect(_isComplete(bytes), isTrue);
        expect(_lastPageGranule(bytes), 5000 * OggOpus.samplesPerFrame);
        expect(_names(dir), ['long.ogg', 'long.opus']);

        final sentinel = DateTime.now().add(const Duration(minutes: 7));
        sidecar.setLastModifiedSync(sentinel);
        expect(await OggOpus.ensurePlayable(src.path), result);
        expect(sidecar.statSync().modified, sentinel);
      },
    );

    test('source lock: mux is dispatched through compute() before rename', () {
      final source = File('lib/audio/ogg_opus.dart').readAsStringSync();
      final computeAt = source.indexOf('compute(_muxRawOpusToTemp');
      final renameAt = source.indexOf('await temp.rename(target.path);');

      expect(
        computeAt,
        greaterThanOrEqualTo(0),
        reason: 'raw mux must be dispatched to a worker isolate via compute()',
      );
      expect(
        source,
        isNot(contains('await _muxRawOpusToTemp(')),
        reason: 'the isolate entry point must not be awaited on the caller',
      );
      expect(
        renameAt,
        greaterThan(computeAt),
        reason: 'the sidecar must be renamed only after the worker mux returns',
      );
    });
  });
}
