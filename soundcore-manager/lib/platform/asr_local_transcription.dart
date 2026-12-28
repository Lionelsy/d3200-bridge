import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../audio/ogg_opus.dart';
import '../audio/opus_pcm_decoder.dart';
import '../l10n/app_l10n.dart';
import '../state/asr_local_notification.dart';
import 'asr_config.dart';
import 'asr_destination.dart';
import 'asr_pcm_source.dart';
import 'asr_transport.dart';

/// Renders one destination identity for the user.
///
/// Thin wrapper over [describeTranscriptionDestination] for libraries that
/// already import this file but cannot import `asr_destination.dart` (the
/// files-screen part files take their imports from `files_screen.dart`).
String describeLocalTranscriptionDestination(
  AppLocalizations l,
  TranscriptionDestination? destination, {
  required bool off,
}) => describeTranscriptionDestination(l, destination, off: off);

/// Renders which identity fields changed between two destinations.
String describeLocalTranscriptionDestinationChange(
  AppLocalizations l,
  TranscriptionDestination previous,
  TranscriptionDestination next,
) => describeTranscriptionDestinationChange(l, previous, next);

/// One 16 kHz PCM16 mono WAV chunk in, recognized text out.
typedef WavChunkUpload = Future<String> Function(List<int> wavBytes);

/// Upload that also accepts a cancellation token for the in-flight request.
typedef AbortableWavChunkUpload =
    Future<String> Function(List<int> wavBytes, {AsrRequestAbort? abort});

/// Whole-file 16 kHz PCM transcriber used by adapter-backed profiles.
typedef WholeFilePcmUpload =
    Future<String> Function(
      Uint8List pcm16k, {
      required void Function(double fraction) onProgress,
      required bool Function() isCancelled,
      required Future<void> Function() verifyUnchanged,
      required void Function(String noticeKey) onNotice,
    });

/// A bare-Opus frame decoder; the production implementation wraps
/// [OpusPcmDecoder] and tests inject scripted ones.
abstract interface class PcmFrameDecoder {
  Uint8List? decodeFrame(Uint8List frame);
  void dispose();
}

/// Production [PcmFrameDecoder] over the App's 48 kHz mono decoder.
class OpusPcmFrameDecoder implements PcmFrameDecoder {
  OpusPcmFrameDecoder() : _decoder = OpusPcmDecoder();

  final OpusPcmDecoder _decoder;

  @override
  Uint8List? decodeFrame(Uint8List frame) => _decoder.decodeFrame(frame);

  @override
  void dispose() => _decoder.dispose();
}

PcmFrameDecoder _defaultDecoderFactory() => OpusPcmFrameDecoder();

/// A user-facing local-transcription failure; [message] is shown verbatim.
class LocalTranscriptionFailure implements Exception {
  const LocalTranscriptionFailure(this.message);

  final String message;

  @override
  String toString() => 'LocalTranscriptionFailure: $message';
}

/// The user cancelled the running job at a chunk boundary.
class LocalTranscriptionCancelled implements Exception {
  const LocalTranscriptionCancelled();

  @override
  String toString() => 'LocalTranscriptionCancelled';
}

enum LocalTranscriptionStatus {
  done,
  doneUnpersisted,
  cancelled,
  failed,
  keptExisting,
  destinationChanged,
}

/// Narrow progress signal for one local transcription job.
///
/// Chunk updates only replace the `ValueListenable` value; the controller is
/// notified once at the start edge and once in `finally`.
@immutable
class LocalTranscriptionProgress {
  const LocalTranscriptionProgress({
    required this.fileId,
    required this.path,
    this.fraction = 0,
    this.uploadedChunks = 0,
    this.cancelling = false,
    this.starting = false,
  });

  final int fileId;
  final String path;

  /// Uploaded fraction of the input file, clamped to 0..1.
  final double fraction;
  final int uploadedChunks;

  /// The user asked to stop; the current upload may still finish.
  final bool cancelling;

  /// The job was claimed but the ASR handle (secret read) is not open yet.
  final bool starting;

  LocalTranscriptionProgress copyWith({
    double? fraction,
    int? uploadedChunks,
    bool? cancelling,
    bool? starting,
  }) {
    return LocalTranscriptionProgress(
      fileId: fileId,
      path: path,
      fraction: fraction ?? this.fraction,
      uploadedChunks: uploadedChunks ?? this.uploadedChunks,
      cancelling: cancelling ?? this.cancelling,
      starting: starting ?? this.starting,
    );
  }

  bool matches({int? fileId, String? path}) =>
      (fileId != null && fileId == this.fileId) ||
      (path != null && path == this.path);
}

/// Result of one [LocalTranscriptionService.transcribe] run after the
/// controller applied it to the transcript store.
@immutable
class LocalTranscriptionOutcome {
  const LocalTranscriptionOutcome({
    required this.status,
    required this.message,
    this.text = '',
    this.notice,
    this.noticeKey,
    this.partial = false,
    this.destinationChanged = false,
    this.destinationOff = false,
    this.previousDestination,
    this.newDestination,
    this.remainingPaths = const <String>[],
  });

  factory LocalTranscriptionOutcome.done(
    String text, {
    String? notice,
    String? noticeKey,
    bool partial = false,
  }) => LocalTranscriptionOutcome(
    status: LocalTranscriptionStatus.done,
    message: notice == null
        ? AppL10n.current.asrLocalDone
        : '${AppL10n.current.asrLocalDone}\n$notice',
    text: text,
    notice: notice,
    noticeKey: noticeKey,
    partial: partial,
  );

  const LocalTranscriptionOutcome.failed(this.message)
    : status = LocalTranscriptionStatus.failed,
      text = '',
      notice = null,
      noticeKey = null,
      partial = false,
      destinationChanged = false,
      destinationOff = false,
      previousDestination = null,
      newDestination = null,
      remainingPaths = const <String>[];

  final LocalTranscriptionStatus status;

  /// User-facing copy; the UI shows it verbatim.
  final String message;

  /// Stitched text, or `''` when nothing was produced.
  final String text;

  /// Optional user-visible notice appended to the completion message.
  final String? notice;

  /// Semantic ARB key backing [notice], when one exists.
  final String? noticeKey;

  /// True when the result (or, for [LocalTranscriptionStatus.keptExisting],
  /// the rejected replacement) is known to be incomplete.
  final bool partial;

  /// True when a running task paused because its authorized destination
  /// changed; [remainingPaths] lists the items still to transcribe.
  final bool destinationChanged;

  /// True when the pause is because transcription was turned off.
  final bool destinationOff;

  /// Destination the task was authorized to use; null when no destination was
  /// available at start.
  final TranscriptionDestination? previousDestination;

  /// Destination observed after the change; null when transcription is off or
  /// no destination is available.
  final TranscriptionDestination? newDestination;

  /// Paths not transcribed by this call (the paused task's remaining work).
  final List<String> remainingPaths;
}

/// Splits a 16 kHz PCM16 stream into fixed-size upload chunks.
///
/// [add] hands back every complete chunk the buffer can form (0..n), so a
/// single large read yields multiple upload points; [flush] hands back the
/// short tail exactly once.
class Pcm16Chunker {
  Pcm16Chunker({required int chunkSeconds})
    : this._(chunkSeconds < 1 ? 1 : chunkSeconds);

  Pcm16Chunker._(int seconds)
    : chunkSeconds = seconds,
      _buffer = Uint8List(seconds * 32000);

  final int chunkSeconds;
  final Uint8List _buffer;
  int _length = 0;

  /// 16 kHz × 2 bytes × 1 second.
  int get chunkBytes => chunkSeconds * 32000;

  int get bufferedBytes => _length;

  List<Uint8List> add(List<int> bytes) {
    if (bytes.isEmpty) return const <Uint8List>[];
    final chunks = <Uint8List>[];
    var offset = 0;
    while (offset < bytes.length) {
      final take = math.min(chunkBytes - _length, bytes.length - offset);
      _buffer.setRange(_length, _length + take, bytes, offset);
      _length += take;
      offset += take;
      if (_length == chunkBytes) {
        chunks.add(Uint8List.fromList(_buffer));
        _length = 0;
      }
    }
    return chunks;
  }

  Uint8List? flush() {
    if (_length == 0) return null;
    final tail = Uint8List.fromList(Uint8List.sublistView(_buffer, 0, _length));
    _length = 0;
    return tail;
  }
}

/// Parsed fixed 44-byte header of an App-written PCM16 mono WAV.
///
/// The data length uses the same `min(declared, fileLength - 44)` clamp as
/// `AudioDuration.wavDurationFromHeader` so the two parsers cannot disagree.
@immutable
class WavPcm16Header {
  const WavPcm16Header({
    required this.sampleRate,
    required this.dataOffset,
    required this.dataLength,
  });

  static const int headerBytes = 44;

  final int sampleRate;

  /// Always [headerBytes]: only the App's fixed header is supported.
  final int dataOffset;
  final int dataLength;

  static WavPcm16Header? parse(Uint8List header, int fileLength) {
    if (!OggOpus.isWav(header)) return null;
    if (header.length < headerBytes) return null;
    if (!formatSupported(header)) return null;
    final data = ByteData.sublistView(header);
    final declared = data.getUint32(40, Endian.little);
    final available = math.max(0, fileLength - headerBytes);
    final dataLength = math.min(declared, available);
    if (dataLength <= 0) return null;
    return WavPcm16Header(
      sampleRate: data.getUint32(24, Endian.little),
      dataOffset: headerBytes,
      dataLength: dataLength,
    );
  }

  /// PCM (1), mono, 16-bit, 16 kHz or 48 kHz, and a literal `data` tag.
  static bool formatSupported(Uint8List header) {
    if (header.length < headerBytes) return false;
    final data = ByteData.sublistView(header);
    final audioFormat = data.getUint16(20, Endian.little);
    final channels = data.getUint16(22, Endian.little);
    final sampleRate = data.getUint32(24, Endian.little);
    final bitsPerSample = data.getUint16(34, Endian.little);
    if (audioFormat != 1 || channels != 1 || bitsPerSample != 16) {
      return false;
    }
    if (sampleRate != 16000 && sampleRate != 48000) return false;
    return header[36] == 0x64 && // d
        header[37] == 0x61 && // a
        header[38] == 0x74 && // t
        header[39] == 0x61; // a
  }
}

/// Streams one local recording into PCM16 for local transcription.
///
/// `.wav` reads payload after the fixed 44-byte header; `.opus` decodes bare
/// 160-byte frames (a short tail frame is decoded too, like
/// `OpusWave.convertRawFile`); `.ogg` falls back to the sibling `.opus` because
/// it is only the playable derivative. `.opus.bin` is refused before any file
/// access. Extensions are matched case-insensitively. Mutation detection is
/// done through [verifyUnchanged] once per upload chunk and once after the
/// upload loop, so a file replaced by a download during the run fails closed.
class LocalPcm16Reader {
  LocalPcm16Reader._({
    required this.sampleRate,
    required this.totalInputBytes,
    required this._file,
    required int fileLength,
    required DateTime modified,
    required this._wav,
    required this._input,
    required this._decoder,
  }) : _initialLength = fileLength,
       _initialModified = modified;

  static Future<LocalPcm16Reader> open(
    String path, {
    PcmFrameDecoder Function()? decoderFactory,
  }) async {
    final lower = path.toLowerCase();
    // Before any file access: ciphertext must never reach the Opus decoder.
    if (lower.endsWith('.opus.bin')) {
      throw LocalTranscriptionFailure(
        AppL10n.current.libraryEncryptedCannotTranscribe,
      );
    }
    if (lower.endsWith('.ogg')) {
      final sibling = await _findOpusSibling(path);
      if (sibling == null) {
        throw LocalTranscriptionFailure(AppL10n.current.asrLocalMissingOpus);
      }
      return _openOpus(sibling, decoderFactory ?? _defaultDecoderFactory);
    }
    if (lower.endsWith('.opus')) {
      return _openOpus(path, decoderFactory ?? _defaultDecoderFactory);
    }
    if (lower.endsWith('.wav')) return _openWav(path);
    throw LocalTranscriptionFailure(AppL10n.current.asrLocalUnsupportedFormat);
  }

  static Future<String?> _findOpusSibling(String path) async {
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

  static Future<LocalPcm16Reader> _openWav(String path) async {
    final file = File(path);
    final stat = await file.stat();
    final length = stat.size;
    final input = await file.open();
    try {
      final header = await input.read(WavPcm16Header.headerBytes);
      if (!OggOpus.isWav(header) || header.length < WavPcm16Header.headerBytes) {
        throw LocalTranscriptionFailure(AppL10n.current.asrLocalNotWav);
      }
      final parsed = WavPcm16Header.parse(header, length);
      if (parsed == null) {
        if (!WavPcm16Header.formatSupported(header)) {
          throw LocalTranscriptionFailure(
            AppL10n.current.asrLocalUnsupportedWav,
          );
        }
        throw LocalTranscriptionFailure(AppL10n.current.asrLocalWavNoAudio);
      }
      await input.setPosition(parsed.dataOffset);
      final reader = LocalPcm16Reader._(
        sampleRate: parsed.sampleRate,
        totalInputBytes: parsed.dataLength,
        file: file,
        fileLength: length,
        modified: stat.modified,
        wav: true,
        input: input,
        decoder: null,
      );
      reader._statChecks = 1;
      return reader;
    } catch (_) {
      await input.close();
      rethrow;
    }
  }

  static Future<LocalPcm16Reader> _openOpus(
    String path,
    PcmFrameDecoder Function() decoderFactory,
  ) async {
    final file = File(path);
    final stat = await file.stat();
    final length = stat.size;
    final input = await file.open();
    try {
      final prefix = await input.read(12);
      await input.setPosition(0);
      if (OggOpus.isOgg(prefix)) {
        throw LocalTranscriptionFailure(AppL10n.current.asrLocalRawOpusRequired);
      }
      final reader = LocalPcm16Reader._(
        sampleRate: OggOpus.sampleRate,
        totalInputBytes: length,
        file: file,
        fileLength: length,
        modified: stat.modified,
        wav: false,
        input: input,
        decoder: decoderFactory(),
      );
      reader._statChecks = 1;
      return reader;
    } catch (_) {
      await input.close();
      rethrow;
    }
  }

  final File _file;
  final int _initialLength;
  final DateTime _initialModified;
  final bool _wav;
  RandomAccessFile? _input;
  PcmFrameDecoder? _decoder;

  /// PCM sample rate of the source: 48000 for Opus and App-written 48k WAV,
  /// 16000 for a 16k WAV (those are uploaded without resampling).
  final int sampleRate;
  final int totalInputBytes;
  int consumedInputBytes = 0;
  int decodedFrames = 0;
  int tailBytes = 0;
  bool _closed = false;
  int _statChecks = 0;

  /// Number of stat calls made by [open] and [verifyUnchanged].
  @visibleForTesting
  int get statChecks => _statChecks;

  Uint8List _carry = Uint8List(0);

  /// Share of the input already read, clamped to 0..1.
  double get fraction {
    if (totalInputBytes <= 0) return 1;
    return (consumedInputBytes / totalInputBytes).clamp(0.0, 1.0);
  }

  Future<Uint8List?> read() async {
    final input = _input;
    if (input == null) return null;
    if (_wav) return _readWav(input);
    return _readOpus(input);
  }

  Future<Uint8List?> _readWav(RandomAccessFile input) async {
    final remaining = totalInputBytes - consumedInputBytes;
    if (remaining <= 0) return null;
    final chunk = await input.read(math.min(32768, remaining));
    if (chunk.isEmpty) return null;
    consumedInputBytes += chunk.length;
    return chunk;
  }

  Future<Uint8List?> _readOpus(RandomAccessFile input) async {
    final pcm = BytesBuilder(copy: false);
    while (true) {
      final raw = await input.read(OggOpus.frameSize * 100);
      if (raw.isEmpty) {
        final tail = _carry;
        if (tail.isNotEmpty) {
          _carry = Uint8List(0);
          _decodeInto(pcm, tail);
          if (pcm.isNotEmpty) return pcm.takeBytes();
        }
        if (decodedFrames == 0) {
          throw LocalTranscriptionFailure(AppL10n.current.asrLocalOpusDecodeFailed);
        }
        return null;
      }
      consumedInputBytes += raw.length;
      final data = _carry.isEmpty ? raw : _concat(_carry, raw);
      final completeLength =
          (data.length ~/ OggOpus.frameSize) * OggOpus.frameSize;
      for (
        var offset = 0;
        offset < completeLength;
        offset += OggOpus.frameSize
      ) {
        _decodeInto(
          pcm,
          Uint8List.sublistView(data, offset, offset + OggOpus.frameSize),
        );
      }
      if (completeLength == data.length) {
        _carry = Uint8List(0);
      } else {
        _carry = Uint8List.fromList(data.sublist(completeLength));
        tailBytes = _carry.length;
      }
      if (pcm.isNotEmpty) return pcm.takeBytes();
      // Let the event loop breathe between decode batches (same pattern as
      // OpusWave.convertRawFile) so a long recording never starves the UI.
      await Future<void>.delayed(Duration.zero);
    }
  }

  void _decodeInto(BytesBuilder pcm, Uint8List frame) {
    final decoder = _decoder;
    if (decoder == null) return;
    final decoded = decoder.decodeFrame(frame);
    if (decoded == null || decoded.isEmpty) return;
    decodedFrames++;
    pcm.add(decoded);
  }

  /// Re-checks size and mtime against the baseline taken at open.
  ///
  /// Callers verify once per upload chunk and once after the upload loop; the
  /// failed check reports a change and also counts in [statChecks].
  Future<void> verifyUnchanged() async {
    _statChecks++;
    final stat = await _file.stat();
    if (stat.size != _initialLength || stat.modified != _initialModified) {
      throw LocalTranscriptionFailure(AppL10n.current.asrLocalFileChanged);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final input = _input;
    _input = null;
    if (input != null) await input.close();
    _decoder?.dispose();
    _decoder = null;
  }

  static Uint8List _concat(Uint8List left, Uint8List right) {
    final joined = Uint8List(left.length + right.length)
      ..setRange(0, left.length, left)
      ..setRange(left.length, left.length + right.length, right);
    return joined;
  }
}

/// Reads one local recording, downsamples 48 kHz sources to 16 kHz, chunks and
/// uploads them in order, and stitches the recognized text.
class LocalTranscriptionService {
  const LocalTranscriptionService({
    this._decoderFactory = _defaultDecoderFactory,
    this._retryPolicy = const AsrRetryPolicy(),
    this._cancelPollInterval = const Duration(milliseconds: 100),
    this._completionGate = const LocalTranscriptionCompletionGate(),
  });

  final PcmFrameDecoder Function() _decoderFactory;
  final AsrRetryPolicy _retryPolicy;
  final Duration _cancelPollInterval;
  final LocalTranscriptionCompletionGate _completionGate;

  Future<String> transcribe({
    required String path,
    required AsrSettings settings,
    required WavChunkUpload upload,
    void Function(int uploadedChunks, double fraction)? onProgress,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
  }) async {
    final stopwatch = Stopwatch()..start();
    final reader = await LocalPcm16Reader.open(
      path,
      decoderFactory: _decoderFactory,
    );
    final abort = AsrRequestAbort();
    final AbortableWavChunkUpload? abortable =
        upload is AbortableWavChunkUpload ? upload : null;
    Timer? pollTimer;
    var closed = false;
    if (cancelSignal != null) {
      unawaited(
        cancelSignal.then<void>(
          (_) => abort.abort(),
          onError: (Object _, StackTrace _) => abort.abort(),
        ),
      );
    }
    if (isCancelled != null) {
      pollTimer = Timer.periodic(_cancelPollInterval, (_) {
        if (closed || abort.isAborted) return;
        try {
          if (isCancelled()) abort.abort();
        } catch (_) {
          // A throwing predicate must not break the job.
        }
      });
    }
    bool cancelledNow() {
      if (abort.isAborted) return true;
      try {
        return isCancelled?.call() ?? false;
      } catch (_) {
        return false;
      }
    }

    Future<String> raceUpload(Future<String> future) {
      if (abort.isAborted) {
        future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
        return Future<String>.error(const AsrRequestCancelledException());
      }
      final completer = Completer<String>();
      var settled = false;
      void finishValue(String value) {
        if (settled) return;
        settled = true;
        completer.complete(value);
      }

      void finishError(Object error, StackTrace stack) {
        if (settled) return;
        settled = true;
        completer.completeError(error, stack);
      }

      abort.whenAborted.then((_) {
        if (settled) return;
        settled = true;
        completer.completeError(const AsrRequestCancelledException());
      });
      future.then(finishValue, onError: finishError);
      return completer.future;
    }

    Future<void> sleepCancellable(Duration delay) {
      if (abort.isAborted || delay <= Duration.zero) {
        return Future<void>.value();
      }
      final completer = Completer<void>();
      Timer? timer;
      var settled = false;
      void finish() {
        if (settled) return;
        settled = true;
        timer?.cancel();
        if (!completer.isCompleted) completer.complete();
      }

      timer = Timer(delay, finish);
      abort.whenAborted.then((_) => finish());
      return completer.future;
    }

    try {
      final AsrDownsampler48to16? downsample = reader.sampleRate == 48000
          ? AsrDownsampler48to16()
          : null;
      final chunker = Pcm16Chunker(chunkSeconds: settings.chunkSeconds);
      var text = '';
      var uploadedChunks = 0;

      Future<void> uploadChunk(List<int> pcm16k) async {
        if (cancelledNow()) {
          throw const AsrRequestCancelledException();
        }
        await reader.verifyUnchanged();
        final wav = buildWav16k(pcm16k);
        final part = await _retryPolicy.run<String>(
          () async {
            if (cancelledNow()) {
              throw const AsrRequestCancelledException();
            }
            final Future<String> call;
            if (abortable != null) {
              call = Future<String>.sync(() => abortable(wav, abort: abort));
            } else {
              call = Future<String>.sync(() => upload(wav));
            }
            return raceUpload(call);
          },
          shouldStop: cancelledNow,
          sleep: sleepCancellable,
        );
        if (cancelledNow()) {
          throw const AsrRequestCancelledException();
        }
        text = joinAsrText(text, part);
        uploadedChunks++;
        if (cancelledNow()) {
          throw const AsrRequestCancelledException();
        }
        onProgress?.call(uploadedChunks, reader.fraction);
      }

      try {
        while (true) {
          final raw = await reader.read();
          if (raw == null) break;
          final pcm16k = downsample == null ? raw : downsample.process(raw);
          if (pcm16k.isEmpty) continue;
          for (final chunk in chunker.add(pcm16k)) {
            await uploadChunk(chunk);
          }
        }
        final tail = chunker.flush();
        if (tail != null) await uploadChunk(tail);
        await reader.verifyUnchanged();
      } on AsrRequestCancelledException {
        throw const LocalTranscriptionCancelled();
      } on AsrTransportException catch (error) {
        throw LocalTranscriptionFailure(redactAsrSecretText(error.message));
      }

      if (text.trim().isEmpty) return text;
      if (cancelledNow()) {
        throw const LocalTranscriptionCancelled();
      }
      await _notifyCompletion(
        fileName: p.basename(path),
        elapsed: stopwatch.elapsed,
        abort: abort,
        cancelledNow: cancelledNow,
      );
      if (cancelledNow()) {
        throw const LocalTranscriptionCancelled();
      }
      return text;
    } finally {
      closed = true;
      pollTimer?.cancel();
      await reader.close();
    }
  }

  /// Transcribes one whole local file through a profile-backed PCM runner.
  ///
  /// The legacy [transcribe] path keeps its chunked WAV uploads; cloud
  /// adapters need the decoded 16 kHz PCM as a whole so Doubao can split
  /// ≤10 min silence segments, IAT can segment ≤55 s, and LFASR can receive
  /// one WAV with `fileMode=auto` routing.
  Future<String> transcribeWholeFile({
    required String path,
    required WholeFilePcmUpload run,
    void Function(int uploadedChunks, double fraction)? onProgress,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
    void Function(String noticeKey)? onNotice,
    Duration progressInterval = const Duration(milliseconds: 150),
  }) async {
    final stopwatch = Stopwatch()..start();
    final reader = await LocalPcm16Reader.open(
      path,
      decoderFactory: _decoderFactory,
    );
    final abort = AsrRequestAbort();
    Timer? pollTimer;
    var closed = false;
    Timer? progressTimer;
    var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
    int? pendingChunks;
    double? pendingFraction;
    int? emittedChunks;
    double? emittedFraction;

    void emitProgress(int chunks, double fraction) {
      final sink = onProgress;
      if (sink == null) return;
      final value = fraction.clamp(0.0, 1.0).toDouble();
      final now = DateTime.now();
      final hasPending = pendingChunks != null;
      if (!hasPending &&
          (emittedChunks == null ||
              now.difference(lastProgressAt) >= progressInterval)) {
        lastProgressAt = now;
        emittedChunks = chunks;
        emittedFraction = value;
        sink(chunks, value);
        return;
      }
      pendingChunks = chunks;
      pendingFraction = value;
      if (progressTimer != null) return;
      final elapsed = now.difference(lastProgressAt);
      final remaining = progressInterval - elapsed;
      progressTimer = Timer(
        remaining.isNegative ? Duration.zero : remaining,
        () {
          progressTimer = null;
          if (closed) return;
          final nextChunks = pendingChunks;
          final nextFraction = pendingFraction;
          pendingChunks = null;
          pendingFraction = null;
          if (nextChunks == null || nextFraction == null) return;
          lastProgressAt = DateTime.now();
          emittedChunks = nextChunks;
          emittedFraction = nextFraction;
          sink(nextChunks, nextFraction);
        },
      );
    }

    void flushProgress() {
      progressTimer?.cancel();
      progressTimer = null;
      final sink = onProgress;
      final nextChunks = pendingChunks;
      final nextFraction = pendingFraction;
      pendingChunks = null;
      pendingFraction = null;
      if (sink == null || nextChunks == null || nextFraction == null) return;
      if (emittedChunks == nextChunks && emittedFraction == nextFraction) {
        return;
      }
      lastProgressAt = DateTime.now();
      emittedChunks = nextChunks;
      emittedFraction = nextFraction;
      sink(nextChunks, nextFraction);
    }
    if (cancelSignal != null) {
      unawaited(
        cancelSignal.then<void>(
          (_) => abort.abort(),
          onError: (Object _, StackTrace _) => abort.abort(),
        ),
      );
    }
    if (isCancelled != null) {
      pollTimer = Timer.periodic(_cancelPollInterval, (_) {
        if (closed || abort.isAborted) return;
        try {
          if (isCancelled()) abort.abort();
        } catch (_) {
          // A throwing predicate must not break the job.
        }
      });
    }
    bool cancelledNow() {
      if (abort.isAborted) return true;
      try {
        return isCancelled?.call() ?? false;
      } catch (_) {
        return false;
      }
    }

    try {
      final downsample = reader.sampleRate == 48000
          ? AsrDownsampler48to16()
          : null;
      final pcm = BytesBuilder(copy: false);
      await reader.verifyUnchanged();
      while (true) {
        if (cancelledNow()) {
          throw const AsrRequestCancelledException();
        }
        final raw = await reader.read();
        if (raw == null) break;
        final pcm16k = downsample == null ? raw : downsample.process(raw);
        if (pcm16k.isEmpty) continue;
        pcm.add(pcm16k);
        emitProgress(0, reader.fraction);
      }
      if (cancelledNow()) {
        throw const AsrRequestCancelledException();
      }
      await reader.verifyUnchanged();
      final pcmBytes = pcm.takeBytes();
      final text = await run(
        pcmBytes,
        onProgress: (fraction) {
          if (cancelledNow()) return;
          emitProgress(0, fraction);
        },
        isCancelled: cancelledNow,
        verifyUnchanged: reader.verifyUnchanged,
        onNotice: onNotice ?? (_) {},
      );
      if (cancelledNow()) {
        throw const AsrRequestCancelledException();
      }
      await reader.verifyUnchanged();
      flushProgress();
      if (text.trim().isEmpty) return text;
      await _notifyCompletion(
        fileName: p.basename(path),
        elapsed: stopwatch.elapsed,
        abort: abort,
        cancelledNow: cancelledNow,
      );
      if (cancelledNow()) {
        throw const AsrRequestCancelledException();
      }
      return text;
    } on AsrRequestCancelledException {
      throw const LocalTranscriptionCancelled();
    } on AsrTransportException catch (error) {
      throw LocalTranscriptionFailure(redactAsrSecretText(error.message));
    } finally {
      closed = true;
      progressTimer?.cancel();
      pollTimer?.cancel();
      await reader.close();
    }
  }

  /// Transcribes one local file through a bounded [LocalPcm16File] run.
  ///
  /// Unlike [transcribeWholeFile], the decoded PCM never accumulates in one
  /// buffer: each provider pulls 16 kHz PCM segments from [LocalPcm16File].
  /// Empty valid WAV files return `''` without invoking [run].
  Future<String> transcribeBounded({
    required String path,
    required BoundedPcmRun run,
    void Function(int uploadedChunks, double fraction)? onProgress,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
    void Function(String noticeKey)? onNotice,
    Duration progressInterval = const Duration(milliseconds: 150),
  }) async {
    final stopwatch = Stopwatch()..start();
    final abort = AsrRequestAbort();
    Timer? pollTimer;
    var closed = false;
    Timer? progressTimer;
    var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
    int? pendingChunks;
    double? pendingFraction;
    int? emittedChunks;
    double? emittedFraction;

    void emitProgress(int chunks, double fraction) {
      final sink = onProgress;
      if (sink == null) return;
      final value = fraction.clamp(0.0, 1.0).toDouble();
      final now = DateTime.now();
      final hasPending = pendingChunks != null;
      if (!hasPending &&
          (emittedChunks == null ||
              now.difference(lastProgressAt) >= progressInterval)) {
        lastProgressAt = now;
        emittedChunks = chunks;
        emittedFraction = value;
        sink(chunks, value);
        return;
      }
      pendingChunks = chunks;
      pendingFraction = value;
      if (progressTimer != null) return;
      final elapsed = now.difference(lastProgressAt);
      final remaining = progressInterval - elapsed;
      progressTimer = Timer(
        remaining.isNegative ? Duration.zero : remaining,
        () {
          progressTimer = null;
          if (closed) return;
          final nextChunks = pendingChunks;
          final nextFraction = pendingFraction;
          pendingChunks = null;
          pendingFraction = null;
          if (nextChunks == null || nextFraction == null) return;
          lastProgressAt = DateTime.now();
          emittedChunks = nextChunks;
          emittedFraction = nextFraction;
          sink(nextChunks, nextFraction);
        },
      );
    }

    void flushProgress() {
      progressTimer?.cancel();
      progressTimer = null;
      final sink = onProgress;
      final nextChunks = pendingChunks;
      final nextFraction = pendingFraction;
      pendingChunks = null;
      pendingFraction = null;
      if (sink == null || nextChunks == null || nextFraction == null) return;
      if (emittedChunks == nextChunks && emittedFraction == nextFraction) {
        return;
      }
      lastProgressAt = DateTime.now();
      emittedChunks = nextChunks;
      emittedFraction = nextFraction;
      sink(nextChunks, nextFraction);
    }

    if (cancelSignal != null) {
      unawaited(
        cancelSignal.then<void>(
          (_) => abort.abort(),
          onError: (Object _, StackTrace _) => abort.abort(),
        ),
      );
    }
    if (isCancelled != null) {
      pollTimer = Timer.periodic(_cancelPollInterval, (_) {
        if (closed || abort.isAborted) return;
        try {
          if (isCancelled()) abort.abort();
        } catch (_) {
          // A throwing predicate must not break the job.
        }
      });
    }
    bool cancelledNow() {
      if (abort.isAborted) return true;
      try {
        return isCancelled?.call() ?? false;
      } catch (_) {
        return false;
      }
    }

    try {
      final file = await LocalPcm16File.open(
        path,
        decoderFactory: _decoderFactory,
        isCancelled: cancelledNow,
      );
      await file.verifyUnchanged();
      if (file.isEmptyAudio) {
        if (cancelledNow()) {
          throw const AsrRequestCancelledException();
        }
        return '';
      }
      final text = await run(
        file,
        AsrLocalPcmCallbacks(
          onProgress: (fraction) {
            if (cancelledNow()) return;
            emitProgress(0, fraction);
          },
          isCancelled: cancelledNow,
          verifyUnchanged: file.verifyUnchanged,
          onNotice: onNotice ?? (_) {},
        ),
      );
      if (cancelledNow()) {
        throw const AsrRequestCancelledException();
      }
      await file.verifyUnchanged();
      flushProgress();
      if (text.trim().isEmpty) return text;
      await _notifyCompletion(
        fileName: p.basename(path),
        elapsed: stopwatch.elapsed,
        abort: abort,
        cancelledNow: cancelledNow,
      );
      if (cancelledNow()) {
        throw const AsrRequestCancelledException();
      }
      return text;
    } on AsrRequestCancelledException {
      throw const LocalTranscriptionCancelled();
    } on FileSystemException catch (error) {
      // Defence in depth: the bounded source already maps its own I/O errors,
      // and a raw one carries the absolute path in its message.
      throw LocalTranscriptionFailure(
        error is PathNotFoundException
            ? AppL10n.current.errorRecordingFileMissing
            : AppL10n.current.asrLocalFileUnreadable,
      );
    } on AsrTransportException catch (error) {
      throw LocalTranscriptionFailure(redactAsrSecretText(error.message));
    } finally {
      closed = true;
      progressTimer?.cancel();
      pollTimer?.cancel();
    }
  }

  Future<void> _notifyCompletion({
    required String fileName,
    required Duration elapsed,
    required AsrRequestAbort abort,
    required bool Function() cancelledNow,
  }) async {
    final notify = Future<void>.sync(
      () => _completionGate.maybeNotify(
        fileName: fileName,
        elapsed: elapsed,
        isCancelled: cancelledNow,
        cancelSignal: abort.whenAborted,
      ),
    );
    final completed = Completer<void>();
    var settled = false;
    void finish([Object? error]) {
      if (settled) return;
      settled = true;
      if (error != null) {
        completed.completeError(error);
      } else if (!completed.isCompleted) {
        completed.complete();
      }
    }

    notify.then<void>(
      (_) => finish(),
      onError: (Object error, StackTrace stack) {
        debugPrint('[ASR] 本地转写完成通知失败');
        finish();
      },
    );
    abort.whenAborted.then((_) => finish(const LocalTranscriptionCancelled()));
    try {
      await completed.future;
    } on LocalTranscriptionCancelled {
      throw const LocalTranscriptionCancelled();
    }
  }
}
