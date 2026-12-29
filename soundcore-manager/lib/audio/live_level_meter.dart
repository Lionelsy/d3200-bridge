import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// One 100 ms measurement of the device's pre-DSP input level.
///
/// The realtime BLE link is fixed at 48 kHz / PCM16 / mono (CONTRIBUTING §5-1),
/// so a window of [LiveLevelMeter.windowSamples] is exactly 100 ms and the
/// value updates at 10 Hz no matter how the decoder splits its packets.
@immutable
class LiveLevel {
  const LiveLevel({
    required this.rmsDb,
    required this.peakDb,
    required this.peakHoldDb,
    required this.clipping,
    required this.litBars,
    this.hasSamples = true,
  });

  /// The quietest value the meter reports; also the value of [silent].
  static const double floorDb = -96;

  /// No window yet, or a take boundary. Different from measured silence.
  static const LiveLevel silent = LiveLevel(
    rmsDb: floorDb,
    peakDb: floorDb,
    peakHoldDb: floorDb,
    clipping: false,
    litBars: 0,
    hasSamples: false,
  );

  /// A silent measurement advances the time axis. A reset clears its history.
  final bool hasSamples;

  /// Window RMS in dBFS (`0` is full scale, [floorDb] is silence).
  final double rmsDb;

  /// Window peak in dBFS.
  final double peakDb;

  /// Decaying peak hold: drops by 10 dB per silent window, never below
  /// [floorDb].
  final double peakHoldDb;

  /// True when this window's peak reached [LiveLevelMeter.clippingPeakDb].
  final bool clipping;

  /// How many of the five bars the *current window* lights.
  ///
  /// Deliberately derived from [rmsDb], not from [peakHoldDb]: silence must go
  /// dark instead of staying lit from a stale peak.
  final int litBars;

  @override
  bool operator ==(Object other) =>
      other is LiveLevel &&
      other.rmsDb == rmsDb &&
      other.peakDb == peakDb &&
      other.peakHoldDb == peakHoldDb &&
      other.clipping == clipping &&
      other.hasSamples == hasSamples &&
      other.litBars == litBars;

  @override
  int get hashCode =>
      Object.hash(rmsDb, peakDb, peakHoldDb, clipping, litBars, hasSamples);

  @override
  String toString() =>
      'LiveLevel(rms: $rmsDb, peak: $peakDb, hold: $peakHoldDb, '
      'clipping: $clipping, bars: $litBars)';
}

/// Aggregates decoded PCM16 into 100 ms level windows.
///
/// This is a narrow [ValueNotifier]: feeding PCM must never notify the
/// [RecorderController] itself at 10 Hz (same pattern as `playbackPosition`).
/// The controller only decodes for the level while [hasObservers] is true or a
/// self-test needs the level, so an idle take with no visible meter stays
/// zero-cost.
class LiveLevelMeter extends ValueNotifier<LiveLevel> {
  LiveLevelMeter() : super(LiveLevel.silent);

  /// 48 kHz × 100 ms = one window; the update rate is 10 Hz.
  static const int windowSamples = 4800;

  /// PCM16 mono bytes per window.
  static const int windowBytes = windowSamples * 2;

  /// RMS thresholds of the five 3×12 bars, in dBFS. A window lights one bar
  /// per threshold it reaches.
  static const List<double> barThresholdsDb = [-48, -36, -24, -12, -3];

  /// A window whose peak reaches this level is reported as clipping.
  static const double clippingPeakDb = -1;

  /// How much the peak hold decays per silent window.
  static const double peakHoldDecayDb = 10;

  final _LiveLevelAccumulator _acc = _LiveLevelAccumulator();

  bool _disposed = false;

  /// Number of complete 100 ms windows flushed so far (test seam).
  @visibleForTesting
  int get debugWindowsFlushed => _acc.windowsFlushed;

  /// Samples buffered for the next window (test seam).
  @visibleForTesting
  int get debugPartialSamples => _acc.samples;

  /// Largest `abs(sample)` in the partial window (test seam).
  @visibleForTesting
  int get debugPartialPeakAbs => _acc.peakAbs;

  /// The controller decodes for the level only while a listener exists.
  ///
  /// `!_disposed` is checked first because `hasListeners` may assert once the
  /// notifier is disposed, and the realtime path can outlive it by a frame.
  bool get hasObservers => !_disposed && hasListeners;

  /// Feeds decoded PCM16 little-endian mono samples.
  ///
  /// Aggregation is by sample count, never by call count: a single Opus packet
  /// may carry up to six 20 ms frames (5760 samples), and the remainder of a
  /// packet belongs to the next window. A trailing odd byte is dropped instead
  /// of being read as half a sample.
  void addPcm16(Uint8List pcm) {
    if (_disposed) return;
    final samples = pcm.length ~/ 2;
    if (samples == 0) return;
    final data = ByteData.sublistView(pcm, 0, samples * 2);
    for (var i = 0; i < samples; i++) {
      final sample = data.getInt16(i * 2, Endian.little);
      final abs = sample < 0 ? -sample : sample;
      final double value = sample.toDouble();
      _acc.samples++;
      _acc.sumSquares += value * value;
      if (abs > _acc.peakAbs) _acc.peakAbs = abs;
      if (_acc.samples == windowSamples) _flushWindow();
    }
  }

  /// Drops the partial window and the peak hold, and republishes silence.
  ///
  /// Called on a take boundary and when the current take's transport ends, so
  /// the hero falls back to the static five bars instead of showing the
  /// previous take's level.
  void reset() {
    if (_disposed) return;
    _acc
      ..samples = 0
      ..sumSquares = 0
      ..peakAbs = 0;
    _acc.peakHoldDb = LiveLevel.floorDb;
    value = LiveLevel.silent;
  }

  void _flushWindow() {
    final double rms = math.sqrt(_acc.sumSquares / windowSamples);
    final double rmsDb = _db(rms);
    final double peakDb = _db(_acc.peakAbs.toDouble());
    // Peak holds decay 10 dB per window and never leave the floor.
    _acc.peakHoldDb = math.max(
      peakDb,
      math.max(LiveLevel.floorDb, _acc.peakHoldDb - peakHoldDecayDb),
    );
    _acc
      ..samples = 0
      ..sumSquares = 0
      ..peakAbs = 0;
    _acc.windowsFlushed++;
    if (_disposed) return;
    final window = LiveLevel(
      rmsDb: rmsDb,
      peakDb: peakDb,
      peakHoldDb: _acc.peakHoldDb,
      clipping: peakDb >= clippingPeakDb,
      litBars: barThresholdsDb.where((threshold) => rmsDb >= threshold).length,
    );
    // ValueNotifier normally coalesces equal values. The history display
    // needs all 100 ms windows, including long stretches of digital silence.
    if (value == window) {
      notifyListeners();
    } else {
      value = window;
    }
  }

  /// `20 * log10(x)` in dBFS with 32768 as full scale, clamped to the floor.
  static double _db(double amplitude) {
    if (amplitude <= 0) return LiveLevel.floorDb;
    final double db = 20 * math.log(amplitude / 32768) / math.ln10;
    return db < LiveLevel.floorDb ? LiveLevel.floorDb : db;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Mutable accumulator behind [LiveLevelMeter] (kept out of the notifier's
/// public surface so the window math stays one place).
class _LiveLevelAccumulator {
  int windowsFlushed = 0;
  int samples = 0;
  double sumSquares = 0;
  int peakAbs = 0;
  double peakHoldDb = LiveLevel.floorDb;
}
