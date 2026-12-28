// Initializing formals for private fields would expose private named
// parameters; readable public names stay private here.
// ignore_for_file: prefer_initializing_formals

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../audio/ogg_opus.dart';
import '../l10n/app_l10n.dart';
import '../state/recording.dart';
import 'asr_local_transcription.dart';
import 'asr_transport.dart'
    show AsrDownsampler48to16, AsrRequestCancelledException;

/// Callbacks supplied while a profile adapter transcribes one local file.
@immutable
class AsrLocalPcmCallbacks {
  const AsrLocalPcmCallbacks({
    required this.onProgress,
    required this.isCancelled,
    required this.verifyUnchanged,
    required this.onNotice,
    this.onSegments,
  });

  final void Function(double fraction) onProgress;
  final bool Function() isCancelled;
  final Future<void> Function() verifyUnchanged;
  final void Function(String noticeKey) onNotice;

  /// Optional timestamped segments produced by a provider that supports them.
  final void Function(List<TranscriptSegment> segments)? onSegments;
}

/// One bounded-profile transcription run: receives the validated file handle
/// and the callbacks wired by [LocalTranscriptionService.transcribeBounded].
typedef BoundedPcmRun =
    Future<String> Function(LocalPcm16File file, AsrLocalPcmCallbacks callbacks);

/// A validated local recording that can be opened repeatedly as a bounded
/// 16 kHz PCM16 stream without reading the whole file into memory.
abstract interface class LocalPcm16File {
  /// Validates the file without buffering audio. The returned future resolves
  /// to the validated file handle; the instance method [open] is provided by
  /// the [LocalPcm16FileSource] extension because a static and an instance
  /// member cannot share the name `open`.
  static Future<LocalPcm16File> open(
    String path, {
    PcmFrameDecoder Function()? decoderFactory,
    bool Function()? isCancelled,
  }) => _withoutRawIoErrors(
    () => _openLocalPcm16File(path, decoderFactory, isCancelled),
  );

  String get path;

  /// WAV payload length (excluding the 44-byte header) or raw Opus size.
  int get inputBytes;

  int get sampleRate;

  /// True for a valid WAV whose clamped payload length is zero.
  bool get isEmptyAudio;

  /// Known 16 kHz PCM16 byte count for WAV files; null for Opus.
  int? get knownPcm16Bytes;

  /// Total decoded/downsampled 16 kHz PCM16 byte count (memoized).
  ///
  /// The Opus counting pass observes the cancellation predicate bound at
  /// [open]; when it fires, counting stops at the next read boundary and
  /// throws [AsrRequestCancelledException].
  Future<int> pcm16Bytes();

  /// Opens a fresh bounded source (new decoder / downsampler state). Callers
  /// use the [LocalPcm16FileSource.open] extension method.
  Future<LocalPcm16Source> openSource();

  /// Fails with `asrLocalFileChanged` when size or mtime changed since open.
  Future<void> verifyUnchanged();
}

/// Instance access to a fresh bounded source over a [LocalPcm16File].
extension LocalPcm16FileSource on LocalPcm16File {
  /// Opens a fresh bounded source (new decoder / downsampler state).
  Future<LocalPcm16Source> open() => openSource();
}

/// Cancellation-aware counting for callers that track an additional abort
/// token (for example a preempted local-engine request).
extension LocalPcm16FileCount on LocalPcm16File {
  /// Like [LocalPcm16File.pcm16Bytes], but the Opus counting pass also stops
  /// when [isCancelled] returns true, throwing [AsrRequestCancelledException].
  Future<int> pcm16BytesWithCancellation(bool Function()? isCancelled) {
    final self = this;
    if (self is _LocalPcm16FileImpl) {
      return self._countPcm16Bytes(isCancelled: isCancelled);
    }
    return self.pcm16Bytes();
  }
}

/// A single sequential 16 kHz PCM16 view over a [LocalPcm16File].
class LocalPcm16Source {
  LocalPcm16Source._(
    this._file,
    this._reader,
    this._downsampler, {
    required bool wav16k,
  }) : _wav16k = wav16k;

  LocalPcm16Source._empty(this._file)
    : _reader = null,
      _downsampler = null,
      _wav16k = false;

  final _LocalPcm16FileImpl _file;
  final LocalPcm16Reader? _reader;
  final AsrDownsampler48to16? _downsampler;
  final bool _wav16k;

  Uint8List _pending = Uint8List(0);
  int? _trailingOddByte;
  bool _closed = false;

  int get inputBytes => _file.inputBytes;

  int get consumedBytes => _reader?.consumedInputBytes ?? 0;

  double get fraction {
    final total = inputBytes;
    if (total <= 0) return 1.0;
    return (consumedBytes / total).clamp(0.0, 1.0);
  }

  Future<void> verifyUnchanged() => _file.verifyUnchanged();

  /// Reads at most [maxBytes] (rounded down to an even count) of 16 kHz PCM.
  ///
  /// A 16 kHz WAV with an odd payload length drops its trailing odd byte; a
  /// 48 kHz source is fed through one stateful downsampler so chunking never
  /// changes the output bytes. Returns null at EOF.
  Future<Uint8List?> read({int maxBytes = 65536}) async {
    if (_closed) return null;
    final reader = _reader;
    if (reader == null) return null;
    final cap = maxBytes < 2 ? 2 : maxBytes - (maxBytes % 2);
    while (true) {
      final pending = _pending;
      if (pending.isNotEmpty) {
        final take = math.min(cap, pending.length);
        final out = Uint8List.fromList(
          Uint8List.sublistView(pending, 0, take),
        );
        _pending = take == pending.length
            ? Uint8List(0)
            : Uint8List.fromList(Uint8List.sublistView(pending, take));
        if (out.isNotEmpty) {
          await Future<void>.delayed(Duration.zero);
          return out;
        }
      }
      final before = reader.consumedInputBytes;
      final Uint8List? raw;
      try {
        raw = await reader.read();
      } on FileSystemException catch (error) {
        throw _boundedSourceFailure(error);
      }
      if (raw == null) return null;
      Uint8List converted;
      if (_wav16k) {
        final total = inputBytes;
        final usableTotal = total - (total % 2);
        final start = math.min(before, usableTotal);
        final end = math.min(before + raw.length, usableTotal);
        if (end <= start) {
          if (raw.isNotEmpty && before + raw.length > usableTotal) {
            _trailingOddByte = raw[raw.length - 1];
          }
          await Future<void>.delayed(Duration.zero);
          continue;
        }
        if (before + raw.length > usableTotal) {
          _trailingOddByte = raw[raw.length - 1];
        }
        converted = Uint8List.fromList(
          Uint8List.sublistView(raw, start - before, end - before),
        );
      } else {
        final downsampler = _downsampler;
        converted = downsampler == null
            ? Uint8List.fromList(raw)
            : downsampler.process(raw);
      }
      if (converted.isEmpty) {
        await Future<void>.delayed(Duration.zero);
        continue;
      }
      _pending = converted;
    }
  }

  int? _takeTrailingOddByte() {
    final value = _trailingOddByte;
    _trailingOddByte = null;
    return value;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _pending = Uint8List(0);
    _trailingOddByte = null;
    final reader = _reader;
    if (reader == null) return;
    try {
      await reader.close();
    } on FileSystemException catch (error) {
      throw _boundedSourceFailure(error);
    }
  }
}

/// Splits a bounded source into fixed-size chunks (last chunk may be short).
class Pcm16FixedChunker {
  Pcm16FixedChunker(this._source, {required int chunkBytes})
    : chunkBytes = chunkBytes < 1 ? 1 : chunkBytes;

  final LocalPcm16Source _source;
  final int chunkBytes;
  int _completedBytes = 0;
  bool _done = false;
  Uint8List _leftover = Uint8List(0);

  /// Sum of the byte lengths handed out by [nextChunk].
  int get completedBytes => _completedBytes;

  Future<Uint8List?> nextChunk() async {
    if (_done && _leftover.isEmpty) return null;
    final builder = BytesBuilder(copy: false);
    var len = 0;
    if (_leftover.isNotEmpty) {
      builder.add(_leftover);
      len = _leftover.length;
      _leftover = Uint8List(0);
    }
    while (len < chunkBytes && !_done) {
      final need = chunkBytes - len;
      final chunk = await _source.read(maxBytes: need);
      if (chunk == null) {
        final odd = _source._takeTrailingOddByte();
        if (odd != null) {
          if (len < chunkBytes) {
            builder.addByte(odd);
            len += 1;
          } else {
            _leftover = Uint8List.fromList(<int>[odd]);
          }
        }
        _done = true;
        break;
      }
      if (chunk.isEmpty) continue;
      if (chunk.length <= need) {
        builder.add(chunk);
        len += chunk.length;
      } else {
        builder.add(Uint8List.sublistView(chunk, 0, need));
        _leftover = Uint8List.fromList(Uint8List.sublistView(chunk, need));
        len += need;
      }
    }
    if (len == 0) {
      _done = true;
      return null;
    }
    _completedBytes += len;
    return builder.takeBytes();
  }
}

/// Splits a bounded 16 kHz PCM16 source into provider-sized segments whose
/// bytes match the legacy whole-buffer splitters exactly.
class Pcm16BoundedSegmenter {
  Pcm16BoundedSegmenter(
    this._source, {
    required int maxSeconds,
    required int lookbackSeconds,
    required int frameBytes,
    int? silenceThresholdRms,
  }) : maxSeconds = maxSeconds < 1 ? 1 : maxSeconds,
       lookbackSeconds = lookbackSeconds < 0 ? 0 : lookbackSeconds,
       frameBytes = frameBytes < 2 ? 2 : frameBytes,
       silenceThresholdRms = silenceThresholdRms,
       _maxBytes = (maxSeconds < 1 ? 1 : maxSeconds) * 32000,
       _storage = Uint8List(
         (maxSeconds < 1 ? 1 : maxSeconds) * 32000 + _segmentReadChunk,
       );

  static const int _segmentReadChunk = 65536;

  final LocalPcm16Source _source;
  final int maxSeconds;
  final int lookbackSeconds;
  final int frameBytes;
  final int? silenceThresholdRms;
  final int _maxBytes;
  final Uint8List _storage;
  int _len = 0;
  bool _eof = false;
  bool _done = false;
  int _completedBytes = 0;

  /// Sum of the byte lengths handed out by [nextSegment].
  int get completedBytes => _completedBytes;

  Future<Uint8List?> nextSegment() async {
    if (_done) return null;
    while (_len <= _maxBytes && !_eof) {
      final want = math.min(_segmentReadChunk, _storage.length - _len);
      if (want <= 0) break;
      final chunk = await _source.read(maxBytes: want);
      if (chunk == null || chunk.isEmpty) {
        _eof = true;
        break;
      }
      _storage.setRange(_len, _len + chunk.length, chunk);
      _len += chunk.length;
    }
    if (_len == 0) {
      _done = true;
      return null;
    }
    int cut;
    if (_len <= _maxBytes) {
      cut = _len;
      _done = true;
    } else {
      cut = _pickCut();
      if (cut <= 0 || cut > _maxBytes) cut = _maxBytes;
    }
    final out = Uint8List.fromList(Uint8List.sublistView(_storage, 0, cut));
    final remainder = _len - cut;
    if (remainder > 0) {
      _storage.setRange(0, remainder, _storage, cut);
    }
    _len = remainder;
    _completedBytes += cut;
    return out;
  }

  int _pickCut() {
    var cut = _maxBytes;
    final threshold = silenceThresholdRms;
    final frame = frameBytes;
    if (threshold == null || frame <= 0 || frame > _maxBytes) return cut;
    final lookbackOffset = math.min(
      lookbackSeconds * 32000,
      _maxBytes - frame,
    );
    var pos = 0;
    while (pos + frame <= _maxBytes) {
      if (pos >= lookbackOffset &&
          _isSilentPcm16FrameBytes(_storage, pos, frame, threshold)) {
        cut = pos + frame;
      }
      pos += frame;
    }
    return cut <= 0 ? _maxBytes : cut;
  }
}

bool _isSilentPcm16FrameBytes(
  Uint8List bytes,
  int offset,
  int length,
  int thresholdRms,
) {
  if (length < 2) return true;
  final view = ByteData.sublistView(bytes, offset, offset + length);
  var sumSquares = 0.0;
  var count = 0;
  for (var pos = 0; pos + 1 < length; pos += 2) {
    final sample = view.getInt16(pos, Endian.little);
    sumSquares += sample * sample;
    count++;
  }
  if (count == 0) return true;
  return math.sqrt(sumSquares / count) < thresholdRms;
}

class _LocalPcm16FileImpl implements LocalPcm16File {
  _LocalPcm16FileImpl({
    required this.path,
    required String mediaPath,
    required int baselineLength,
    required DateTime baselineModified,
    required this.sampleRate,
    required this.inputBytes,
    required this.isEmptyAudio,
    required this.knownPcm16Bytes,
    required PcmFrameDecoder Function() decoderFactory,
    required bool Function()? isCancelled,
    required bool wav16k,
  }) : _mediaPath = mediaPath,
       _baselineLength = baselineLength,
       _baselineModified = baselineModified,
       _decoderFactory = decoderFactory,
       _isCancelled = isCancelled,
       _wav16k = wav16k;

  @override
  final String path;
  final String _mediaPath;
  final int _baselineLength;
  final DateTime _baselineModified;
  final PcmFrameDecoder Function() _decoderFactory;
  final bool Function()? _isCancelled;
  final bool _wav16k;

  @override
  final int sampleRate;
  @override
  final int inputBytes;
  @override
  final bool isEmptyAudio;
  @override
  final int? knownPcm16Bytes;

  int? _memoizedPcm16Bytes;

  @override
  Future<int> pcm16Bytes() => _countPcm16Bytes();

  Future<int> _countPcm16Bytes({bool Function()? isCancelled}) async {
    final known = knownPcm16Bytes;
    if (known != null) return known;
    final memoized = _memoizedPcm16Bytes;
    if (memoized != null) return memoized;
    bool cancelled() {
      for (final predicate in <bool Function()?>[_isCancelled, isCancelled]) {
        if (predicate == null) continue;
        try {
          if (predicate()) return true;
        } catch (_) {
          // A throwing predicate must not break counting.
        }
      }
      return false;
    }

    if (cancelled()) throw const AsrRequestCancelledException();
    final source = await openSource();
    var total = 0;
    try {
      while (true) {
        if (cancelled()) throw const AsrRequestCancelledException();
        final chunk = await source.read();
        if (cancelled()) throw const AsrRequestCancelledException();
        if (chunk == null) break;
        total += chunk.length;
      }
    } finally {
      await source.close();
    }
    await verifyUnchanged();
    _memoizedPcm16Bytes = total;
    return total;
  }

  @override
  Future<LocalPcm16Source> openSource() => _withoutRawIoErrors(_openSource);

  Future<LocalPcm16Source> _openSource() async {
    await verifyUnchanged();
    if (isEmptyAudio) return LocalPcm16Source._empty(this);
    final reader = await LocalPcm16Reader.open(
      _mediaPath,
      decoderFactory: _decoderFactory,
    );
    try {
      await verifyUnchanged();
    } catch (_) {
      await reader.close();
      rethrow;
    }
    final downsampler = sampleRate == 48000 ? AsrDownsampler48to16() : null;
    return LocalPcm16Source._(
      this,
      reader,
      downsampler,
      wav16k: _wav16k,
    );
  }

  @override
  Future<void> verifyUnchanged() => _withoutRawIoErrors(() async {
    final stat = await File(_mediaPath).stat();
    if (stat.size != _baselineLength || stat.modified != _baselineModified) {
      throw LocalTranscriptionFailure(AppL10n.current.asrLocalFileChanged);
    }
  });
}

/// Localized, path-free failure for a raw file-system error of the bounded
/// source.
///
/// dart:io exceptions carry the absolute path in their message and `path`;
/// neither may reach the user-visible failure or the log.
LocalTranscriptionFailure _boundedSourceFailure(Object error) {
  final l = AppL10n.current;
  if (error is PathNotFoundException) {
    return LocalTranscriptionFailure(l.errorRecordingFileMissing);
  }
  return LocalTranscriptionFailure(l.asrLocalFileUnreadable);
}

/// Runs [action] with every raw file-system error replaced by a path-free
/// [LocalTranscriptionFailure]. Other exceptions pass through unchanged.
Future<T> _withoutRawIoErrors<T>(Future<T> Function() action) async {
  try {
    return await action();
  } on FileSystemException catch (error) {
    throw _boundedSourceFailure(error);
  }
}

Future<LocalPcm16File> _openLocalPcm16File(
  String path,
  PcmFrameDecoder Function()? decoderFactory,
  bool Function()? isCancelled,
) async {
  final factory = decoderFactory ?? OpusPcmFrameDecoder.new;
  final lower = path.toLowerCase();
  if (lower.endsWith('.opus.bin')) {
    throw LocalTranscriptionFailure(
      AppL10n.current.libraryEncryptedCannotTranscribe,
    );
  }
  var mediaPath = path;
  if (lower.endsWith('.ogg')) {
    final sibling = await _findOpusSibling(path);
    if (sibling == null) {
      throw LocalTranscriptionFailure(AppL10n.current.asrLocalMissingOpus);
    }
    mediaPath = sibling;
  }
  final mediaLower = mediaPath.toLowerCase();
  if (mediaLower.endsWith('.opus')) {
    final file = File(mediaPath);
    final stat = await file.stat();
    final input = await file.open();
    try {
      final prefix = await input.read(12);
      if (OggOpus.isOgg(prefix)) {
        throw LocalTranscriptionFailure(
          AppL10n.current.asrLocalRawOpusRequired,
        );
      }
    } finally {
      await input.close();
    }
    return _LocalPcm16FileImpl(
      path: path,
      mediaPath: mediaPath,
      baselineLength: stat.size,
      baselineModified: stat.modified,
      sampleRate: OggOpus.sampleRate,
      inputBytes: stat.size,
      isEmptyAudio: false,
      knownPcm16Bytes: null,
      decoderFactory: factory,
      isCancelled: isCancelled,
      wav16k: false,
    );
  }
  if (mediaLower.endsWith('.wav')) {
    final file = File(mediaPath);
    final stat = await file.stat();
    final length = stat.size;
    final input = await file.open();
    try {
      final header = await input.read(WavPcm16Header.headerBytes);
      if (!OggOpus.isWav(header) ||
          header.length < WavPcm16Header.headerBytes) {
        throw LocalTranscriptionFailure(AppL10n.current.asrLocalNotWav);
      }
      if (!WavPcm16Header.formatSupported(header)) {
        throw LocalTranscriptionFailure(
          AppL10n.current.asrLocalUnsupportedWav,
        );
      }
      final parsed = WavPcm16Header.parse(header, length);
      if (parsed == null) {
        final sampleRate = ByteData.sublistView(
          header,
        ).getUint32(24, Endian.little);
        return _LocalPcm16FileImpl(
          path: path,
          mediaPath: mediaPath,
          baselineLength: length,
          baselineModified: stat.modified,
          sampleRate: sampleRate,
          inputBytes: 0,
          isEmptyAudio: true,
          knownPcm16Bytes: 0,
          decoderFactory: factory,
          isCancelled: isCancelled,
          wav16k: sampleRate == 16000,
        );
      }
      final dataLength = parsed.dataLength;
      final known = parsed.sampleRate == 16000
          ? dataLength - (dataLength % 2)
          : 2 * ((dataLength ~/ 2) ~/ 3);
      return _LocalPcm16FileImpl(
        path: path,
        mediaPath: mediaPath,
        baselineLength: length,
        baselineModified: stat.modified,
        sampleRate: parsed.sampleRate,
        inputBytes: dataLength,
        isEmptyAudio: false,
        knownPcm16Bytes: known,
        decoderFactory: factory,
        isCancelled: isCancelled,
        wav16k: parsed.sampleRate == 16000,
      );
    } finally {
      await input.close();
    }
  }
  throw LocalTranscriptionFailure(AppL10n.current.asrLocalUnsupportedFormat);
}

Future<String?> _findOpusSibling(String path) async {
  final direct = '${p.withoutExtension(path)}.opus';
  try {
    if (await File(direct).exists()) return direct;
  } catch (_) {}
  final stem = p.basenameWithoutExtension(path);
  try {
    final candidates = <String>[];
    await for (final entity in Directory(
      p.dirname(path),
    ).list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (p.basenameWithoutExtension(name) != stem) continue;
      if (p.extension(name).toLowerCase() != '.opus') continue;
      candidates.add(entity.path);
    }
    if (candidates.isEmpty) return null;
    candidates.sort();
    return candidates.first;
  } catch (_) {
    return null;
  }
}
