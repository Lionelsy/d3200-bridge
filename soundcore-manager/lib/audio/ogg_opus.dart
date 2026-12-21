import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;

import '../l10n/app_l10n.dart';

/// Wrap D3200 raw AES-decrypted Opus frames (fixed 160-byte slices) into an
/// Ogg Opus file playable by AVFoundation / just_audio.
///
/// Device stream is not Ogg-containerized — bare concatenation of 160-B frames
/// (device protocol duration heuristic ≈ 20 ms/frame @ 48 kHz mono).
class OggOpus {
  OggOpus._();

  static const frameSize = 160;
  static const sampleRate = 48000;
  static const samplesPerFrame = 960; // 20 ms @ 48 kHz

  /// `EEXIST` errno on macOS/Linux. Only this code from
  /// `File.create(exclusive: true)` means "this scratch name is taken"; every
  /// other errno is a real filesystem failure.
  static const int _eexistErrno = 17;

  static const int _maxTempAttempts = 1000;

  static const int _packetsPerPage = 50;

  /// Stream read size for the muxer; matches the decoder chunking in
  /// `opus_wave.dart` and is a multiple of [frameSize].
  static const int _readChunkBytes = frameSize * 100;

  /// Reserves a unique sibling of [target] with `exclusive: true`.
  ///
  /// A fixed `<target>.tmp` would let two exports of the same name overwrite
  /// each other's scratch bytes. The caller owns the returned (zero-byte)
  /// file and must delete it on failure; a successful `rename` moves it onto
  /// [target].
  static Future<File> _reserveTemp(File target) async {
    for (var attempt = 0; attempt < _maxTempAttempts; attempt++) {
      final candidate = File(
        attempt == 0 ? '${target.path}.tmp' : '${target.path}.tmp.$attempt',
      );
      try {
        await candidate.create(exclusive: true);
        return candidate;
      } on FileSystemException catch (error) {
        if (error.osError?.errorCode == _eexistErrno) continue;
        rethrow;
      }
    }
    throw StateError(AppL10n.current.localLibraryTempFileCreateFailed);
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Cleanup is best effort; the caller sees the original failure.
    }
  }

  /// `isWav` needs 12 bytes and `isOgg` 4, so 12 bytes is enough to classify a
  /// file without loading the (possibly hundreds of MB) WAV export.
  static const _headerProbeBytes = 12;

  /// First `OggS` page + `OpusHead` packet. 27-byte page header, one lacing
  /// byte and the 8-byte magic fit in 36; 64 leaves room for a multi-packet
  /// first page.
  static const _oggHeadProbeBytes = 64;

  /// An Ogg page is at most 27 + 255 + 255*255 bytes; this tail window always
  /// contains the final page's start. 27 extra bytes keep the `audio_duration`
  /// style reverse scan simple.
  static const _oggTailProbeBytes = 64 * 1024 + 27;

  /// Reads at most [_headerProbeBytes] leading bytes of [file].
  ///
  /// Loops instead of issuing one `read(12)`: `RandomAccessFile.read` may
  /// return a short read, and treating a short read as EOF would misclassify
  /// a WAV as raw Opus and mux garbage.
  static Future<Uint8List> _readHead(File file) =>
      _readPrefix(file, _headerProbeBytes);

  /// Reads at most [count] leading bytes, looping over short reads.
  ///
  /// Used with 12 bytes to classify a source (a FIFO must not be read to EOF)
  /// and with 64 bytes to inspect an Ogg sidecar's first `OpusHead` packet.
  static Future<Uint8List> _readPrefix(File file, int count) async {
    final input = await file.open();
    try {
      final head = BytesBuilder(copy: false);
      while (head.length < count) {
        final chunk = await input.read(count - head.length);
        if (chunk.isEmpty) break; // EOF
        head.add(chunk);
      }
      return head.toBytes();
    } finally {
      await input.close();
    }
  }

  /// Reads the last [length] bytes of a file known to be [fileLength] bytes.
  static Future<Uint8List> _readTail(
    File file,
    int length,
    int fileLength,
  ) async {
    final input = await file.open();
    try {
      await input.setPosition(fileLength - length);
      final tail = BytesBuilder(copy: false);
      while (tail.length < length) {
        final chunk = await input.read(length - tail.length);
        if (chunk.isEmpty) break; // EOF
        tail.add(chunk);
      }
      return tail.toBytes();
    } finally {
      await input.close();
    }
  }

  static bool isOgg(List<int> bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x4F &&
      bytes[1] == 0x67 &&
      bytes[2] == 0x67 &&
      bytes[3] == 0x53;

  static bool _isOggAt(List<int> bytes, int offset) =>
      offset >= 0 &&
      offset + 4 <= bytes.length &&
      bytes[offset] == 0x4F &&
      bytes[offset + 1] == 0x67 &&
      bytes[offset + 2] == 0x67 &&
      bytes[offset + 3] == 0x53;

  static bool isWav(List<int> bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x41 &&
      bytes[10] == 0x56 &&
      bytes[11] == 0x45;

  /// Whether [head]/[tail] describe a complete CBR-ish Ogg Opus file.
  ///
  /// The cache must never be trusted on size and mtime alone: an interrupted
  /// write can leave a valid `OggS`/`OpusHead` prefix whose final page is
  /// truncated. Checks, in order:
  ///
  /// 1. the first page starts with `OggS` and its body starts with `OpusHead`;
  /// 2. the last page found in [tail] carries EOS and a positive granule;
  /// 3. that page ends exactly at [fileLength].
  ///
  /// 3 is the actual truncation test; 1 and 2 reject a file that only contains
  /// the header pages. A false positive from payload bytes spelling `OggS` is
  /// avoided by requiring the candidate page to end at EOF.
  static bool isCompleteOgg({
    required Uint8List head,
    required Uint8List tail,
    required int fileLength,
  }) =>
      _certifiedGranule(head: head, tail: tail, fileLength: fileLength) != null;

  /// Returns the last page's granule when the file passes [isCompleteOgg].
  static int? _certifiedGranule({
    required Uint8List head,
    required Uint8List tail,
    required int fileLength,
  }) {
    if (fileLength <= 0 || head.length < 36 || !isOgg(head)) return null;
    final bodyStart = 27 + head[26];
    const magic = 'OpusHead';
    if (bodyStart + magic.length > head.length) return null;
    for (var i = 0; i < magic.length; i++) {
      if (head[bodyStart + i] != magic.codeUnitAt(i)) return null;
    }
    final page = _lastOggPage(tail, fileLength);
    if (page == null) return null;
    if ((page.headerType & 0x04) == 0) return null; // EOS
    if (page.granule <= 0) return null;
    return page.granule;
  }

  /// The last complete page in [tail], or null.
  ///
  /// A page candidate only counts when its lacing table says it ends at
  /// [fileLength]; that rejects `OggS` bytes that happen to appear inside the
  /// last page's payload.
  static ({int headerType, int granule})? _lastOggPage(
    Uint8List tail,
    int fileLength,
  ) {
    final base = fileLength - tail.length;
    if (base < 0) return null;
    final data = ByteData.sublistView(tail);
    for (var i = tail.length - 27; i >= 0; i--) {
      if (!_isOggAt(tail, i)) continue;
      final segmentCount = tail[i + 26];
      final headerEnd = i + 27 + segmentCount;
      if (headerEnd > tail.length) continue;
      var bodyLength = 0;
      for (var s = 0; s < segmentCount; s++) {
        bodyLength += tail[i + 27 + s];
      }
      if (base + headerEnd + bodyLength != fileLength) continue;
      return (
        headerType: tail[i + 5],
        granule: data.getUint64(i + 6, Endian.little),
      );
    }
    return null;
  }

  /// Whether [granule] is the frame count [muxRawFrames] would produce for a
  /// raw stream of [rawLength] bytes.
  ///
  /// `muxRawFrames` counts a trailing partial frame as one packet; the
  /// comparison is therefore on frames, not on `granule / 960 * 160`, so a
  /// non-160-aligned source does not force a rebuild on every play.
  static bool _granuleMatchesRawLength(int granule, int rawLength) {
    if (rawLength <= 0) return false;
    final frames = (rawLength + frameSize - 1) ~/ frameSize;
    return granule ~/ samplesPerFrame == frames;
  }

  /// Reads and validates an app-written `.ogg` sidecar.
  static Future<int?> _sidecarGranuleIfComplete(
    File sidecar,
    int fileLength,
  ) async {
    if (fileLength < 36) return null;
    final head = await _readPrefix(sidecar, _oggHeadProbeBytes);
    final tailLength = math.min(fileLength, _oggTailProbeBytes);
    final tail = await _readTail(sidecar, tailLength, fileLength);
    return _certifiedGranule(head: head, tail: tail, fileLength: fileLength);
  }

  /// Returns path to a playable Ogg file (creates sidecar `*.ogg` if needed).
  ///
  /// A raw `.opus` stream is muxed on a worker isolate into a unique temporary
  /// sibling and renamed into place, so an interrupted write can never leave a
  /// half-written file under the sidecar name. An existing sidecar is reused
  /// only when it is newer than the source, structurally complete, and (for a
  /// regular source) describes the source's current frame count.
  ///
  /// `.opus.bin` is device ciphertext: it is refused instead of being muxed
  /// into a `<id>.opus.bin.ogg` that would play random noise.
  static Future<String> ensurePlayable(String path) async {
    final file = File(path);
    // Keep this pre-check: without it a missing path would surface as
    // PathNotFoundException from open() and a directory as FileSystemException,
    // instead of the StateError below.
    if (!await file.exists()) {
      throw StateError(AppL10n.current.audioErrorFileMissing(path));
    }
    final name = path.split('/').last;
    if (name.endsWith('.opus.bin')) {
      throw StateError(AppL10n.current.recordingRowNotDecrypted);
    }
    final head = await _readHead(file);
    if (head.isEmpty) {
      throw StateError(AppL10n.current.audioErrorEmptyFile);
    }
    // WAV/Ogg are already playable; only the header prefix is needed.
    if (isOgg(head) || isWav(head)) return path;

    final oggPath = path.endsWith('.opus')
        ? '${path.substring(0, path.length - 5)}.ogg'
        : '$path.ogg';
    final oggFile = File(oggPath);
    final rawStat = await file.stat();
    if (rawStat.size <= 0 && rawStat.type == FileSystemEntityType.file) {
      throw StateError(AppL10n.current.audioErrorEmptyFile);
    }
    if (await oggFile.exists()) {
      final oggStat = await oggFile.stat();
      if (oggStat.modified.isAfter(rawStat.modified)) {
        final granule = await _sidecarGranuleIfComplete(oggFile, oggStat.size);
        // A FIFO reports no usable size; its sidecar can still be trusted
        // when complete and newer. Regular sources must also match the frame
        // count, which is what detects an appended/replaced source even when
        // the mtime comparison is inconclusive.
        final matchesSource =
            rawStat.type != FileSystemEntityType.file ||
            _granuleMatchesRawLength(granule ?? 0, rawStat.size);
        if (granule != null && matchesSource) return oggPath;
      }
    }

    await _writeMuxedAtomic(
      path,
      oggFile,
      expectedSourceSize: rawStat.type == FileSystemEntityType.file
          ? rawStat.size
          : null,
      expectedSourceModified: rawStat.type == FileSystemEntityType.file
          ? rawStat.modified
          : null,
    );
    return oggPath;
  }

  /// Muxes [sourcePath] to [target] through a unique temporary sibling.
  ///
  /// The temporary file is structurally validated before `rename`, so a
  /// truncated or non-Ogg mux result never becomes [target]. When
  /// [expectedSourceSize] is provided, the source is re-stat'ed just before
  /// the rename: a source that changed while the worker isolate was reading
  /// it (resume append, new take, deletion) fails instead of publishing a
  /// sidecar for bytes that no longer exist.
  static Future<void> _writeMuxedAtomic(
    String sourcePath,
    File target, {
    required int? expectedSourceSize,
    required DateTime? expectedSourceModified,
  }) async {
    final temp = await _reserveTemp(target);
    try {
      await compute(_muxRawOpusToTemp, (
        source: sourcePath,
        temp: temp.path,
        emptyMessage: AppL10n.current.audioErrorEmptyFile,
      ));
      final writtenLength = await temp.length();
      final head = await _readPrefix(temp, _oggHeadProbeBytes);
      final tailLength = math.min(writtenLength, _oggTailProbeBytes);
      final tail = await _readTail(temp, tailLength, writtenLength);
      final granule = _certifiedGranule(
        head: head,
        tail: tail,
        fileLength: writtenLength,
      );
      if (granule == null ||
          (expectedSourceSize != null &&
              !_granuleMatchesRawLength(granule, expectedSourceSize))) {
        throw StateError(AppL10n.current.audioErrorPlayableInvalid);
      }
      if (expectedSourceSize != null && expectedSourceModified != null) {
        final current = await File(sourcePath).stat();
        if (current.type != FileSystemEntityType.file ||
            current.size != expectedSourceSize ||
            current.modified != expectedSourceModified) {
          throw StateError(AppL10n.current.audioErrorSourceChanged);
        }
      }
      await temp.rename(target.path);
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  /// Writes a playable copy of [sourcePath] to [targetPath].
  ///
  /// This is the export/share path, not the playback sidecar cache: it never
  /// reuses an existing target and never falls back to the source bytes.
  ///
  /// - `.opus.bin` still holds device ciphertext, so it is refused outright.
  /// - WAV and Ogg are already playable and are copied unchanged.
  /// - A raw `.opus` frame stream is muxed into Ogg Opus on a worker isolate.
  ///
  /// Both branches first write to a unique `exclusive` sibling
  /// (`<target>.tmp`, `<target>.tmp.1`, …) and only then rename it onto
  /// [targetPath]. The final name is never written directly, so a failed
  /// copy/mux cannot leave a half-written file under the user-visible name.
  /// Any failure removes the temporary file and rethrows; a raw frame stream
  /// is never handed to another application.
  static Future<void> writePlayableTo(
    String sourcePath,
    String targetPath,
  ) async {
    final sourceName = sourcePath.split('/').last;
    if (sourceName.endsWith('.opus.bin')) {
      throw StateError(AppL10n.current.errorEncryptedFileCannotExport);
    }
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw StateError(AppL10n.current.audioErrorFileMissing(sourcePath));
    }
    final head = await _readHead(source);
    if (head.isEmpty) {
      throw StateError(AppL10n.current.audioErrorEmptyFile);
    }
    final target = File(targetPath);
    if (isOgg(head) || isWav(head)) {
      if (target.absolute.path != source.absolute.path) {
        final temp = await _reserveTemp(target);
        try {
          await source.copy(temp.path);
          await temp.rename(targetPath);
        } catch (_) {
          await _deleteQuietly(temp);
          rethrow;
        }
      }
      return;
    }
    if (!sourceName.endsWith('.opus')) {
      throw StateError(AppL10n.current.asrLocalUnsupportedFormat);
    }

    final sourceStat = await source.stat();
    await _writeMuxedAtomic(
      sourcePath,
      target,
      expectedSourceSize: sourceStat.type == FileSystemEntityType.file
          ? sourceStat.size
          : null,
      expectedSourceModified: sourceStat.type == FileSystemEntityType.file
          ? sourceStat.modified
          : null,
    );
  }

  /// Isolate entry point for [writePlayableTo]; takes only sendable values.
  ///
  /// Streams the source in [_readChunkBytes] chunks and writes one Ogg page at
  /// a time to [job.temp], so peak memory stays proportional to a page instead
  /// of the whole recording.
  static Future<void> _muxRawOpusToTemp(
    ({String source, String temp, String emptyMessage}) job,
  ) async {
    final input = await File(job.source).open();
    RandomAccessFile? output;
    try {
      final first = input.readSync(_readChunkBytes);
      if (first.isEmpty) {
        throw StateError(job.emptyMessage);
      }
      output = await File(job.temp).open(mode: FileMode.write);
      final out = output;
      _muxPackets(
        _packetsFromFile(input, first),
        (page) => out.writeFromSync(page),
      );
      out.flushSync();
    } finally {
      // Nested so a failing close cannot skip the remaining handle.
      try {
        if (output != null) await output.close();
      } finally {
        await input.close();
      }
    }
  }

  /// Splits an in-memory raw stream into 160-byte packets plus an optional
  /// short tail packet.
  static Iterable<Uint8List> _packetsFromBytes(Uint8List raw) sync* {
    if (raw.length >= frameSize) {
      var o = 0;
      while (o + frameSize <= raw.length) {
        yield Uint8List.sublistView(raw, o, o + frameSize);
        o += frameSize;
      }
      if (o < raw.length) {
        yield Uint8List.sublistView(raw, o);
      }
    } else {
      yield raw;
    }
  }

  /// Streams packets out of [source], starting with the already-read
  /// [firstChunk].
  ///
  /// Short reads are carried into the next chunk; the sub-frame remainder only
  /// becomes a packet at EOF. Every yielded packet owns its own buffer so it
  /// stays valid after the reader advances.
  static Iterable<Uint8List> _packetsFromFile(
    RandomAccessFile source,
    Uint8List firstChunk,
  ) sync* {
    var carry = Uint8List(0);
    var chunk = firstChunk;
    while (true) {
      final data = carry.isEmpty
          ? chunk
          : (Uint8List(carry.length + chunk.length)
              ..setRange(0, carry.length, carry)
              ..setRange(carry.length, carry.length + chunk.length, chunk));
      final completeLength = (data.length ~/ frameSize) * frameSize;
      for (var offset = 0; offset < completeLength; offset += frameSize) {
        yield Uint8List.fromList(
          Uint8List.sublistView(data, offset, offset + frameSize),
        );
      }
      carry = completeLength == data.length
          ? Uint8List(0)
          : Uint8List.fromList(data.sublist(completeLength));
      chunk = source.readSync(_readChunkBytes);
      if (chunk.isEmpty) {
        if (carry.isNotEmpty) {
          yield carry;
        }
        return;
      }
    }
  }

  /// Builds and emits the complete page sequence (BOS head, tags, data pages
  /// with the last page marked EOS) for [packets].
  ///
  /// This is the single page-assembly path shared by [muxRawFrames] and the
  /// streamed temp-file muxer, so both produce identical bytes.
  static void _muxPackets(
    Iterable<Uint8List> packets,
    void Function(Uint8List page) sink,
  ) {
    const serial = 0x41524B52; // 'ARKR'
    var seq = 0;
    sink(
      _page(
        packets: [_opusHead(channels: 1, sampleRate: sampleRate)],
        serial: serial,
        sequence: seq++,
        granule: 0,
        bos: true,
      ),
    );
    sink(
      _page(
        packets: [_opusTags()],
        serial: serial,
        sequence: seq++,
        granule: 0,
      ),
    );

    var granule = 0;
    final batch = <Uint8List>[];
    void flush({required bool eos}) {
      granule += samplesPerFrame * batch.length;
      sink(
        _page(
          packets: batch,
          serial: serial,
          sequence: seq++,
          granule: granule,
          eos: eos,
        ),
      );
      batch.clear();
    }

    for (final packet in packets) {
      if (batch.length == _packetsPerPage) {
        flush(eos: false);
      }
      batch.add(_trimTrailingZeros(packet));
    }
    if (batch.isNotEmpty) {
      flush(eos: true);
    }
  }

  /// Mux fixed-size (or trailing partial) frames into Ogg Opus bytes.
  static Uint8List muxRawFrames(Uint8List raw) {
    if (raw.isEmpty) {
      throw StateError(AppL10n.current.audioErrorNoAudioData);
    }
    final out = BytesBuilder(copy: false);
    _muxPackets(_packetsFromBytes(raw), out.add);
    return out.toBytes();
  }

  static Uint8List _trimTrailingZeros(Uint8List f) {
    var n = f.length;
    while (n > 1 && f[n - 1] == 0) {
      n--;
    }
    return n == f.length ? f : Uint8List.sublistView(f, 0, n);
  }

  static Uint8List _opusHead({required int channels, required int sampleRate}) {
    final b = BytesBuilder(copy: false);
    b.add(ascii('OpusHead'));
    b.addByte(1); // version
    b.addByte(channels);
    b.add(_u16le(3840)); // pre-skip
    b.add(_u32le(sampleRate));
    b.add(_u16le(0)); // output gain
    b.addByte(0); // channel mapping family
    return b.toBytes();
  }

  static Uint8List _opusTags() {
    final b = BytesBuilder(copy: false);
    b.add(ascii('OpusTags'));
    final vendor = ascii('AnkerRecorder');
    b.add(_u32le(vendor.length));
    b.add(vendor);
    b.add(_u32le(0)); // user comment list length
    return b.toBytes();
  }

  static Uint8List ascii(String s) => Uint8List.fromList(s.codeUnits);

  static Uint8List _u16le(int v) =>
      Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);

  static Uint8List _u32le(int v) => Uint8List.fromList([
    v & 0xFF,
    (v >> 8) & 0xFF,
    (v >> 16) & 0xFF,
    (v >> 24) & 0xFF,
  ]);

  static Uint8List _u64le(int v) {
    final o = ByteData(8)..setUint64(0, v, Endian.little);
    return o.buffer.asUint8List();
  }

  static Uint8List _page({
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
    header.add(ascii('OggS'));
    header.addByte(0); // version
    header.addByte(headerType);
    header.add(_u64le(granule));
    header.add(_u32le(serial));
    header.add(_u32le(sequence));
    header.add(_u32le(0)); // CRC placeholder
    header.addByte(segs.length);
    header.add(Uint8List.fromList(segs));

    final page = BytesBuilder(copy: false)
      ..add(header.toBytes())
      ..add(body.toBytes());
    final bytes = Uint8List.fromList(page.toBytes());
    // zero CRC field then compute
    bytes[22] = 0;
    bytes[23] = 0;
    bytes[24] = 0;
    bytes[25] = 0;
    final crc = _oggCrc(bytes);
    bytes[22] = crc & 0xFF;
    bytes[23] = (crc >> 8) & 0xFF;
    bytes[24] = (crc >> 16) & 0xFF;
    bytes[25] = (crc >> 24) & 0xFF;
    return bytes;
  }

  static final Uint32List _crcTable = _buildCrcTable();

  /// Lookup table for the Ogg CRC-32 (poly 0x04C11DB7, non-reflected, init 0).
  static Uint32List _buildCrcTable() {
    final table = Uint32List(256);
    for (var i = 0; i < 256; i++) {
      var crc = i << 24;
      for (var bit = 0; bit < 8; bit++) {
        if ((crc & 0x80000000) != 0) {
          crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF;
        } else {
          crc = (crc << 1) & 0xFFFFFFFF;
        }
      }
      table[i] = crc & 0xFFFFFFFF;
    }
    return table;
  }

  /// Ogg CRC-32 (poly 0x04C11DB7, non-reflected, init 0).
  static int _oggCrc(Uint8List data) {
    var crc = 0;
    for (final byte in data) {
      crc = ((crc << 8) & 0xFFFFFFFF) ^
          _crcTable[((crc >> 24) ^ (byte & 0xFF)) & 0xFF];
    }
    return crc;
  }
}
