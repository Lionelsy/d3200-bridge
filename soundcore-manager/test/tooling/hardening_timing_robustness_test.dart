// Regression guard for timing robustness in the platform hardening tests.
//
// Timing waits must be condition waits or use injected durations, never
// real-clock upper-bound assertions on elapsed time or fixed millisecond
// sleeps that act as timing barriers:
//
// 1. A Stopwatch upper bound equal to or tighter than the waitUntil timeout
//    can fail under load even when behavior is correct: waitUntil checks its
//    deadline only before sleeping, so a condition satisfied after the final
//    2 ms poll returns normally with elapsed > timeout.
// 2. Fixed millisecond sleeps make negative assertions load-dependent: they
//    can pass or fail for the wrong reason.
//
// Short polling intervals below 20 ms inside condition-wait helpers are fine.
// This test asserts the hardening test files contain neither construct.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _files = <String>[
  'test/asr/asr_service_hardening_test.dart',
  'test/audio/audio_input_hardening_test.dart',
  'test/asr/asr_local_transcription_hardening_test.dart',
];

int _lineOf(String source, int offset) =>
    '\n'.allMatches(source.substring(0, offset)).length + 1;

void main() {
  test('hardening tests make no real-clock elapsed upper-bound assertions', () {
    final upperBound = RegExp(
      r'\.elapsed(?:\.inMilliseconds)?\s*,\s*lessThan(?:OrEqualTo)?\s*\(',
    );
    final offenders = <String>[];
    for (final path in _files) {
      final source = File(path).readAsStringSync();
      for (final match in upperBound.allMatches(source)) {
        offenders.add('$path:${_lineOf(source, match.start)}');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'timing waits must be condition waits or injected durations; a '
          'Stopwatch upper bound equal to or tighter than the waitUntil '
          'timeout can fail under load even when behavior is correct',
    );
  });

  test(
    'hardening tests wait by condition instead of fixed millisecond sleeps',
    () {
      final fixedSleep = RegExp(
        r'Future<void>\.delayed\(\s*const Duration\(\s*milliseconds:\s*(\d+)\s*\)\s*\)',
      );
      final offenders = <String>[];
      for (final path in _files) {
        final source = File(path).readAsStringSync();
        for (final match in fixedSleep.allMatches(source)) {
          final ms = int.parse(match.group(1)!);
          // A short polling interval inside a condition-wait helper is not a
          // fixed sleep used as a timing barrier.
          if (ms < 20) continue;
          offenders.add('$path:${_lineOf(source, match.start)} (${ms}ms)');
        }
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'fixed millisecond sleeps are not condition waits: they make '
            'negative assertions load-dependent and can fail or pass for the '
            'wrong reason',
      );
    },
  );
}
