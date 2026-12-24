import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Default UTF-8 byte cap for local request context. Kept in sync with the
/// local engine helper and profile option cap.
const int localStreamContextMaxBytes = 2048;

/// Tunables for [LocalStreamSegmenter]. All durations are milliseconds and
/// audio is 16 kHz mono PCM16 little-endian.
class LocalStreamSegmenterConfig {
  const LocalStreamSegmenterConfig({
    this.sampleRate = 16000,
    this.frameMs = 20,
    this.rmsThreshold = 0.0025,
    this.preRollMs = 200,
    this.minSpeechMs = 300,
    this.pauseMs = 700,
    this.backpressurePauseMs = 1000,
    this.hangoverMs = 160,
    this.draftStartMs = 4000,
    this.draftIntervalMs = 3000,
    this.maxSegmentMs = 16000,
    this.softCutWindowMs = 2000,
    this.rtfBackpressureThreshold = 0.65,
    this.rtfRecoveryThreshold = 0.55,
    this.rtfEmaAlpha = 0.3,
    this.noiseFloorMax = 0.008,
    this.noiseFloorMultiplier = 2.2,
    this.noiseFloorEmaAlpha = 0.02,
  });

  final int sampleRate;
  final int frameMs;
  final double rmsThreshold;
  final int preRollMs;
  final int minSpeechMs;
  final int pauseMs;
  final int backpressurePauseMs;
  final int hangoverMs;
  final int draftStartMs;
  final int draftIntervalMs;
  final int maxSegmentMs;
  final int softCutWindowMs;
  final double rtfBackpressureThreshold;
  final double rtfRecoveryThreshold;
  final double rtfEmaAlpha;

  /// Upper bound of the adaptive background-noise floor (RMS, 0..1 FS).
  final double noiseFloorMax;

  /// Effective speech threshold is `max(rmsThreshold, noiseFloor * multiplier)`.
  final double noiseFloorMultiplier;

  /// Slow EMA factor applied to inactive frames only.
  final double noiseFloorEmaAlpha;

  int get frameBytes => (sampleRate * frameMs ~/ 1000) * 2;
}

class _StoredFrame {
  const _StoredFrame(this.bytes, this.rms, this.active, this.startMs);

  final Uint8List bytes;
  final double rms;
  final bool active;

  /// Stream-relative start time of this frame in milliseconds.
  final int startMs;
}

/// Pure-Dart frame-RMS VAD and streaming segmenter for 16 kHz PCM16 mono.
///
/// It skips silence, keeps a pre-roll so speech onsets are not clipped, emits
/// natural-pause segments, emits rate-limited draft snapshots for long
/// utterances, and softly splits a continuous utterance at the lowest-energy
/// frame in the trailing window. It also tracks an EMA of inference RTF so
/// callers can suppress draft previews and relax segmentation when the local
/// backend approaches real time.
class LocalStreamSegmenter {
  LocalStreamSegmenter({
    this.config = const LocalStreamSegmenterConfig(),
    this.onSegment,
    this.onDraft,
    this.onTimedSegment,
  }) {
    _frameBytes = config.frameBytes;
    _frameMs = config.frameMs;
    _preRollFrames = math.max(0, config.preRollMs ~/ config.frameMs);
    _hangoverFrames = math.max(0, config.hangoverMs ~/ config.frameMs);
    _maxContentFrames = math.max(1, config.maxSegmentMs ~/ config.frameMs);
    _softCutWindowFrames = math.max(
      1,
      config.softCutWindowMs ~/ config.frameMs,
    );
    _draftStartMs = config.draftStartMs;
    _draftIntervalMs = config.draftIntervalMs;
    _backpressurePauseMs = config.backpressurePauseMs;
    _pauseMs = config.pauseMs;
    _minSpeechMs = config.minSpeechMs;
    _rmsThreshold = config.rmsThreshold;
    _rtfBackpressureThreshold = config.rtfBackpressureThreshold;
    _rtfRecoveryThreshold = config.rtfRecoveryThreshold;
    _rtfEmaAlpha = config.rtfEmaAlpha.clamp(0.0, 1.0).toDouble();
    _noiseFloorMax = math.max(0.0, config.noiseFloorMax);
    _noiseFloorMultiplier = math.max(0.0, config.noiseFloorMultiplier);
    _noiseFloorEmaAlpha = config.noiseFloorEmaAlpha
        .clamp(0.0, 1.0)
        .toDouble();
  }

  final LocalStreamSegmenterConfig config;
  final void Function(Uint8List pcm16)? onSegment;
  final void Function(Uint8List pcm16)? onDraft;

  /// Emitted with each committed segment together with its stream-relative
  /// `(startMs, endMs)` range (16 kHz PCM16 frames, 20 ms each by default).
  final void Function(Uint8List pcm16, int startMs, int endMs)? onTimedSegment;

  late final int _frameBytes;
  late final int _frameMs;
  late final int _preRollFrames;
  late final int _hangoverFrames;
  late final int _maxContentFrames;
  late final int _softCutWindowFrames;
  late final int _draftStartMs;
  late final int _draftIntervalMs;
  late final int _backpressurePauseMs;
  late final int _pauseMs;
  late final int _minSpeechMs;
  late final double _rmsThreshold;
  late final double _rtfBackpressureThreshold;
  late final double _rtfRecoveryThreshold;
  late final double _rtfEmaAlpha;
  late final double _noiseFloorMax;
  late final double _noiseFloorMultiplier;
  late final double _noiseFloorEmaAlpha;

  Uint8List _byteCarry = Uint8List(0);
  final List<_StoredFrame> _preRoll = <_StoredFrame>[];
  final List<_StoredFrame> _frames = <_StoredFrame>[];
  int _preRollFramesInSegment = 0;
  int _effectiveSpeechMs = 0;
  int _trailingSilenceMs = 0;
  int _lastActiveIndex = -1;
  int _lastDraftAtMs = 0;
  int _frameIndex = 0;

  double _rtfEma = 0;
  bool _hasRtfObservation = false;
  bool _backpressured = false;
  double _noiseFloor = 0;

  double get rtfEma => _rtfEma;

  /// Current adaptive background-noise floor estimate.
  double get noiseFloor => _noiseFloor;

  /// Current speech activity threshold in RMS FS.
  double get activeThreshold =>
      math.max(_rmsThreshold, _noiseFloor * _noiseFloorMultiplier);

  bool get isBackpressured => _backpressured;

  bool get hasActiveSpeech => _frames.isNotEmpty && _effectiveSpeechMs > 0;

  int get pendingSegmentBytes => _frames.length * _frameBytes;

  int get effectiveSpeechMs => _effectiveSpeechMs;

  int get effectivePauseMs => _backpressured ? _backpressurePauseMs : _pauseMs;

  void addPcm16(Uint8List bytes) {
    if (bytes.isEmpty) return;
    final combined = Uint8List(_byteCarry.length + bytes.length);
    combined.setRange(0, _byteCarry.length, _byteCarry);
    combined.setRange(_byteCarry.length, combined.length, bytes);
    var offset = 0;
    while (offset + _frameBytes <= combined.length) {
      final frame = Uint8List.fromList(
        combined.sublist(offset, offset + _frameBytes),
      );
      offset += _frameBytes;
      final startMs = _frameIndex * _frameMs;
      _frameIndex++;
      _processFrame(frame, startMs);
    }
    if (offset == combined.length) {
      _byteCarry = Uint8List(0);
    } else {
      _byteCarry = Uint8List.fromList(combined.sublist(offset));
    }
  }

  void flush() {
    _byteCarry = Uint8List(0);
    if (_frames.isNotEmpty && _effectiveSpeechMs >= _minSpeechMs) {
      final end = _cutIndexWithHangover();
      if (end > 0) _emitCommittedRange(0, end);
    }
    _resetToIdleFromTail(const <_StoredFrame>[]);
  }

  void observeInference({required int inferenceMs, required int audioMs}) {
    if (inferenceMs < 0 || audioMs <= 0) return;
    final sample = inferenceMs / audioMs;
    if (!_hasRtfObservation) {
      _hasRtfObservation = true;
      _rtfEma = sample;
    } else {
      _rtfEma = _rtfEmaAlpha * sample + (1 - _rtfEmaAlpha) * _rtfEma;
    }
    if (!_backpressured && _rtfEma >= _rtfBackpressureThreshold) {
      _backpressured = true;
    } else if (_backpressured && _rtfEma <= _rtfRecoveryThreshold) {
      _backpressured = false;
    }
  }

  void _processFrame(Uint8List bytes, int startMs) {
    final rms = _rms(bytes);
    final active = rms >= activeThreshold;
    if (!active && _noiseFloorEmaAlpha > 0) {
      final next =
          _noiseFloor + _noiseFloorEmaAlpha * (rms - _noiseFloor);
      _noiseFloor = next.clamp(0.0, _noiseFloorMax).toDouble();
    }
    final frame = _StoredFrame(bytes, rms, active, startMs);

    if (_frames.isEmpty) {
      if (!active) {
        _appendPreRoll(frame);
        return;
      }
      _frames.addAll(_preRoll);
      _preRollFramesInSegment = _preRoll.length;
      _preRoll.clear();
      _frames.add(frame);
      _effectiveSpeechMs = _frameMs;
      _trailingSilenceMs = 0;
      _lastActiveIndex = _frames.length - 1;
      _lastDraftAtMs = 0;
    } else {
      _frames.add(frame);
      if (active) {
        _effectiveSpeechMs += _frameMs;
        _trailingSilenceMs = 0;
        _lastActiveIndex = _frames.length - 1;
      } else {
        _trailingSilenceMs += _frameMs;
      }
    }

    final pauseThresholdMs = effectivePauseMs;
    if (_trailingSilenceMs >= pauseThresholdMs) {
      if (_effectiveSpeechMs >= _minSpeechMs) {
        final cutIndex = _cutIndexWithHangover();
        _emitCommittedRange(0, cutIndex);
        _resetToIdleFromTail(_frames.sublist(cutIndex));
      } else {
        _resetToIdleFromTail(_frames);
      }
      return;
    }

    final contentFrames = _frames.length - _preRollFramesInSegment;
    if (contentFrames >= _maxContentFrames) {
      _softCut();
      return;
    }

    if (contentFrames <= 0) return;
    final contentDurationMs = contentFrames * _frameMs;
    if (contentDurationMs < _draftStartMs) return;
    if (_lastDraftAtMs != 0 &&
        contentDurationMs - _lastDraftAtMs < _draftIntervalMs) {
      return;
    }
    if (_backpressured) return;
    final draftEnd = _cutIndexWithHangover();
    if (draftEnd <= 0) return;
    _lastDraftAtMs = contentDurationMs;
    onDraft?.call(_concatFrames(0, draftEnd));
  }

  void _appendPreRoll(_StoredFrame frame) {
    if (_preRollFrames <= 0) return;
    _preRoll.add(frame);
    if (_preRoll.length > _preRollFrames) {
      _preRoll.removeAt(0);
    }
  }

  int _cutIndexWithHangover() {
    if (_lastActiveIndex < 0) return 0;
    final end = _lastActiveIndex + 1 + _hangoverFrames;
    return math.min(end, _frames.length);
  }

  void _softCut() {
    final end = _frames.length;
    final windowStart = math.max(
      _preRollFramesInSegment,
      end - _softCutWindowFrames,
    );
    var bestIndex = windowStart;
    var bestRms = _frames[windowStart].rms;
    for (var index = windowStart + 1; index < end; index++) {
      final rms = _frames[index].rms;
      if (rms < bestRms) {
        bestRms = rms;
        bestIndex = index;
      }
    }
    final cutIndex = bestIndex + 1;
    _emitCommittedRange(0, cutIndex);
    final remaining = _frames.sublist(cutIndex);
    if (remaining.isEmpty) {
      _resetToIdleFromTail(const <_StoredFrame>[]);
      return;
    }
    var activeMs = 0;
    var trailingSilenceMs = 0;
    var lastActiveIndex = -1;
    for (var index = 0; index < remaining.length; index++) {
      if (remaining[index].active) {
        activeMs += _frameMs;
        trailingSilenceMs = 0;
        lastActiveIndex = index;
      } else {
        trailingSilenceMs += _frameMs;
      }
    }
    if (activeMs == 0 || lastActiveIndex < 0) {
      _resetToIdleFromTail(remaining);
      return;
    }
    _frames
      ..clear()
      ..addAll(remaining);
    _preRollFramesInSegment = 0;
    _effectiveSpeechMs = activeMs;
    _trailingSilenceMs = trailingSilenceMs;
    _lastActiveIndex = lastActiveIndex;
    _lastDraftAtMs = 0;
  }

  void _resetToIdleFromTail(List<_StoredFrame> tail) {
    _frames.clear();
    _preRoll.clear();
    _preRollFramesInSegment = 0;
    _effectiveSpeechMs = 0;
    _trailingSilenceMs = 0;
    _lastActiveIndex = -1;
    _lastDraftAtMs = 0;
    if (_preRollFrames <= 0 || tail.isEmpty) return;
    final start = tail.length > _preRollFrames
        ? tail.length - _preRollFrames
        : 0;
    _preRoll.addAll(tail.sublist(start));
  }

  void _emitCommittedRange(int start, int end) {
    if (end <= start) return;
    final pcm = _concatFrames(start, end);
    final startMs = _frames[start].startMs;
    final endMs = _frames[end - 1].startMs + _frameMs;
    onSegment?.call(pcm);
    onTimedSegment?.call(pcm, startMs, endMs);
  }

  Uint8List _concatFrames(int start, int end) {
    final count = end - start;
    if (count <= 0) return Uint8List(0);
    final out = Uint8List(count * _frameBytes);
    var offset = 0;
    for (var index = start; index < end; index++) {
      final bytes = _frames[index].bytes;
      out.setRange(offset, offset + bytes.length, bytes);
      offset += bytes.length;
    }
    return out;
  }

  double _rms(Uint8List bytes) {
    final sampleCount = bytes.length ~/ 2;
    if (sampleCount <= 0) return 0;
    final data = ByteData.sublistView(bytes);
    var sum = 0.0;
    for (var index = 0; index < sampleCount; index++) {
      final sample = data.getInt16(index * 2, Endian.little) / 32768.0;
      sum += sample * sample;
    }
    return math.sqrt(sum / sampleCount);
  }
}


/// Peak-normalization bounds for local-engine (MLX) live and draft segments.
///
/// Real D3200 raw 16 kHz PCM is quiet (median RMS ≈ 0.0065 FS, p90 ≈ 0.012),
/// so a segment with a valid but low peak is gently amplified toward 0.5 FS
/// (at most 10x / +20 dB) before WAV construction. Silent segments (peak at or
/// below [localNormalizeMinPeak]) are left untouched so VAD noise is never
/// amplified, and already-loud segments (peak at or above
/// [localNormalizeMaxPeak]) are passed through unchanged.
const double localNormalizeTargetPeak = 0.5;
const double localNormalizeMinPeak = 0.002;
const double localNormalizeMaxPeak = 0.35;
const double localNormalizeMaxGain = 10.0;

/// Returns a gently peak-normalized copy of [pcm16] for local-engine WAVs.
///
/// Odd trailing bytes are preserved verbatim; when no scaling applies the
/// input buffer is returned unchanged.
Uint8List normalizePcm16ForLocalEngine(Uint8List pcm16) {
  if (pcm16.length < 2) return pcm16;
  final data = ByteData.sublistView(pcm16);
  var peak = 0;
  for (var offset = 0; offset + 1 < pcm16.length; offset += 2) {
    final sample = data.getInt16(offset, Endian.little);
    final magnitude = sample < 0 ? -sample : sample;
    if (magnitude > peak) peak = magnitude;
  }
  final peakFs = peak / 32768.0;
  if (peakFs <= localNormalizeMinPeak || peakFs >= localNormalizeMaxPeak) {
    return pcm16;
  }
  var gain = localNormalizeTargetPeak / peakFs;
  if (gain > localNormalizeMaxGain) gain = localNormalizeMaxGain;
  if (gain <= 1.0) return pcm16;
  final out = Uint8List.fromList(pcm16);
  final outData = ByteData.sublistView(out);
  for (var offset = 0; offset + 1 < out.length; offset += 2) {
    final sample = data.getInt16(offset, Endian.little);
    final scaled = (sample * gain).round();
    final clamped = scaled > 32767
        ? 32767
        : scaled < -32768
        ? -32768
        : scaled;
    outData.setInt16(offset, clamped, Endian.little);
  }
  return out;
}

/// Truncate [value] to at most [maxBytes] UTF-8 bytes without splitting a
/// code point.
String truncateUtf8ToBytes(String value, int maxBytes) {
  if (maxBytes <= 0 || value.isEmpty) return '';
  if (utf8.encode(value).length <= maxBytes) return value;
  final buffer = StringBuffer();
  var bytes = 0;
  for (final rune in value.runes) {
    final char = String.fromCharCode(rune);
    final length = utf8.encode(char).length;
    if (bytes + length > maxBytes) break;
    buffer.write(char);
    bytes += length;
  }
  return buffer.toString();
}

/// Combine profile hotwords with the trailing [previousChars] characters of
/// the previous committed text as soft context, keeping the result within
/// [maxBytes] UTF-8 bytes. Returns an empty string when context is unsupported
/// or both inputs are empty.
String buildLocalStreamContext({
  required String hotwords,
  required String previousText,
  bool supportsContext = true,
  int previousChars = 48,
  int maxBytes = localStreamContextMaxBytes,
}) {
  if (!supportsContext || maxBytes <= 0) return '';
  final hot = hotwords.trim();
  final previous = previousText.trim();
  var tail = '';
  if (previous.isNotEmpty && previousChars > 0) {
    final runes = previous.runes.toList(growable: false);
    final start = runes.length > previousChars
        ? runes.length - previousChars
        : 0;
    tail = String.fromCharCodes(runes.sublist(start));
  }
  if (hot.isEmpty && tail.isEmpty) return '';
  if (tail.isEmpty) return truncateUtf8ToBytes(hot, maxBytes);
  final tailBytes = utf8.encode(tail).length;
  if (hot.isEmpty) return truncateUtf8ToBytes(tail, maxBytes);
  const separator = ' ';
  final suffix = '$separator$tail';
  final suffixBytes = utf8.encode(suffix).length;
  if (suffixBytes <= maxBytes) {
    final hotBudget = maxBytes - suffixBytes;
    final trimmedHot = truncateUtf8ToBytes(hot, hotBudget);
    if (trimmedHot.isNotEmpty) return '$trimmedHot$suffix';
  }
  if (tailBytes <= maxBytes) return tail;
  return truncateUtf8ToBytes(tail, maxBytes);
}
