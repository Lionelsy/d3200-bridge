// Shared timing and JSON-output helpers for the offline Dart micro-benchmarks
// in this directory.
//
// Every benchmark emits one JSON object with `name`, `samples`, `median`,
// `p95` and `unit`. When `D3200_BENCH_OUT` is set, lines are appended to that
// file; otherwise they are printed as `BENCH_JSON {...}` lines on stdout.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// One measured benchmark result.
@immutable
class BenchMetric {
  const BenchMetric({
    required this.name,
    required this.samples,
    required this.median,
    required this.p95,
    required this.unit,
  });

  final String name;
  final int samples;
  final double median;
  final double p95;
  final String unit;

  Map<String, Object> toJson() => <String, Object>{
    'name': name,
    'samples': samples,
    'median': median,
    'p95': p95,
    'unit': unit,
  };
}

/// Conventional median: middle value for odd counts, the mean of the two
/// middle values for even counts. Does not modify [values].
double benchMedian(List<double> values) {
  if (values.isEmpty) {
    throw ArgumentError.value(values, 'values', 'must not be empty');
  }
  final sorted = List<double>.of(values)..sort();
  final mid = sorted.length ~/ 2;
  if (sorted.length.isOdd) return sorted[mid];
  return (sorted[mid - 1] + sorted[mid]) / 2.0;
}

/// Nearest-rank 95th percentile: the value at rank `ceil(0.95 * n)` (1-based).
///
/// Uses integer arithmetic (`(95 * n + 99) ~/ 100`) so the rank never drifts
/// on floating-point rounding. Does not modify [values].
double benchP95(List<double> values) {
  if (values.isEmpty) {
    throw ArgumentError.value(values, 'values', 'must not be empty');
  }
  final sorted = List<double>.of(values)..sort();
  final rank = (95 * sorted.length + 99) ~/ 100 - 1;
  final index = rank < 0
      ? 0
      : (rank >= sorted.length ? sorted.length - 1 : rank);
  return sorted[index];
}

/// Work performed once per timed sample.
typedef BenchStep = FutureOr<void> Function(int sample);

Future<void> _invoke(BenchStep? step, int sample) async {
  if (step == null) return;
  final result = step(sample);
  if (result is Future<void>) await result;
}

/// Runs [run] for [warmup] warm-up iterations (samples numbered -1, -2, ...)
/// and then [samples] measured iterations (0-based), converting each elapsed
/// duration with [valueOf]. The stopwatch wraps only [run]; [before] is
/// executed before starting the stopwatch and [after] after stopping it.
///
/// Emits the resulting JSON line, then asserts the optional median bounds so
/// a regression fails the test with the benchmark name and threshold in the
/// failure reason.
Future<BenchMetric> benchRun({
  required String name,
  required String unit,
  required int samples,
  int warmup = 1,
  required BenchStep run,
  required double Function(Duration elapsed) valueOf,
  BenchStep? before,
  BenchStep? after,
  double? maxMedian,
  double? minMedian,
}) async {
  if (samples < 1) {
    throw ArgumentError.value(samples, 'samples', 'must be >= 1');
  }
  if (warmup < 0) {
    throw ArgumentError.value(warmup, 'warmup', 'must be >= 0');
  }
  for (var i = 0; i < warmup; i++) {
    final sample = -(i + 1);
    await _invoke(before, sample);
    await _invoke(run, sample);
    await _invoke(after, sample);
  }
  final values = <double>[];
  for (var i = 0; i < samples; i++) {
    await _invoke(before, i);
    final watch = Stopwatch()..start();
    await _invoke(run, i);
    watch.stop();
    await _invoke(after, i);
    values.add(valueOf(watch.elapsed));
  }
  final metric = BenchMetric(
    name: name,
    samples: samples,
    median: benchMedian(values),
    p95: benchP95(values),
    unit: unit,
  );
  _emitMetric(metric);
  if (maxMedian != null) {
    expect(
      metric.median,
      lessThanOrEqualTo(maxMedian),
      reason:
          '$name: median ${metric.median.toStringAsFixed(3)} $unit exceeds '
          'maxMedian $maxMedian',
    );
  }
  if (minMedian != null) {
    expect(
      metric.median,
      greaterThanOrEqualTo(minMedian),
      reason:
          '$name: median ${metric.median.toStringAsFixed(3)} $unit is below '
          'minMedian $minMedian',
    );
  }
  return metric;
}

void _emitMetric(BenchMetric metric) {
  final json = jsonEncode(metric.toJson());
  final outPath = Platform.environment['D3200_BENCH_OUT'];
  if (outPath != null && outPath.isNotEmpty) {
    File(outPath)
        .writeAsStringSync('$json\n', mode: FileMode.append, flush: true);
  } else {
    stdout.writeln('BENCH_JSON $json');
  }
}
