import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source-order contract test for the >2 s long-pause reset in
/// `bridge/main.swift` `schedule(_:)` (R13 A 项).
///
/// What this test CAN prove: inside `schedule(_:)` the long-pause detection
/// (`now.timeIntervalSince(last) > 2.0`) and the state resets
/// (`resetQueueAccounting()` / `resampler.reset()` / `processor.reset()`)
/// appear BEFORE the single resample+DSP pass
/// (`processor.process(resampler.process(...))`), and `resetQueueAccounting()`
/// stays before `player.scheduleBuffer`. The same reset
/// order exists on the engine-restart success path (`finishRestartSuccess`),
/// which the long-pause block is documented to mirror.
///
/// What this test CANNOT prove: audible behaviour (no click, no replay of
/// pre-pause audio after a real >2 s pause) and the 30 min soak — those need
/// a deployed machine and are NOT verified here. The runtime semantics of the
/// resets themselves (reset output == a fresh chain, bit-exact) are covered by
/// `bridge/tests/run-reset-order-tests.sh` (a runnable Swift harness linking
/// AudioProcessor.swift + DriftResampler.swift).
///
/// `schedule(_:)` drives AVAudioEngine, so it cannot run in a unit test; the
/// anchors are exact call texts. Reordering the code or rewriting a call must
/// fail this test on purpose — update the assertions together with the change
/// and state why the new order is safe.
void main() {
  // `flutter test` runs from the package root (soundcore-manager).
  final source = File('../bridge/main.swift').readAsStringSync();

  /// Returns the body of the top-level function starting at [signature].
  ///
  /// A top-level `func` ends at the first `}` in column 0; nested blocks in
  /// this codebase are always indented, so this slice is the function body.
  String topLevelFunction(String signature, String untilLine) {
    final start = source.indexOf(signature);
    if (start < 0) {
      throw StateError('missing anchor: $signature (was the function renamed?)');
    }
    final end = source.indexOf(untilLine, start);
    if (end < 0 || end <= start) {
      throw StateError('missing end anchor: $untilLine');
    }
    return source.substring(start, end);
  }

  final schedule = topLevelFunction(
    'func schedule(_ chunk: Data) {',
    '\n}',
  );
  final restart = topLevelFunction(
    'func finishRestartSuccess(rebindMonitor: Bool) {',
    '\n}',
  );

  /// All non-overlapping offsets of [text] in [haystack].
  List<int> allOffsets(String haystack, String text) {
    final offsets = <int>[];
    var from = 0;
    while (true) {
      final at = haystack.indexOf(text, from);
      if (at < 0) return offsets;
      offsets.add(at);
      from = at + text.length;
    }
  }

  // Exact call anchors. These deliberately include the parentheses/call shape
  // so a mention inside a comment (e.g. the "Order matters" comment above the
  // long-pause block, which writes `resampler.reset / processor.reset`
  // without parentheses) cannot satisfy the guard by accident.
  const pauseGuardText = 'now.timeIntervalSince(last) > 2.0';
  const resamplerResetText = 'resampler.reset()';
  const processorResetText = 'processor.reset()';
  const queueAccountingText = 'resetQueueAccounting()';
  const processPassText = 'processor.process(resampler.process(';
  const scheduleBufferText = 'player.scheduleBuffer(';

  int requireOne(String scope, String text) {
    final offsets = allOffsets(scope, text);
    expect(offsets, hasLength(1),
        reason: 'expected exactly one occurrence of `$text` in this scope, '
            'found ${offsets.length}');
    return offsets.single;
  }

  group('schedule(_:) long-pause reset happens before the resample/DSP pass',
      () {
    test('all anchors exist inside schedule(_:)', () {
      expect(schedule, contains(pauseGuardText));
      expect(schedule, contains(resamplerResetText));
      expect(schedule, contains(processorResetText));
      expect(schedule, contains(queueAccountingText));
      expect(schedule, contains(processPassText));
      expect(schedule, contains(scheduleBufferText));
    });

    test('the long-pause guard runs before both resets', () {
      final pauseGuard = requireOne(schedule, pauseGuardText);
      final resamplerReset = requireOne(schedule, resamplerResetText);
      final processorReset = requireOne(schedule, processorResetText);
      expect(pauseGuard, lessThan(resamplerReset));
      expect(pauseGuard, lessThan(processorReset));
    });

    test('both resets run before the single resample+DSP pass', () {
      final resamplerReset = requireOne(schedule, resamplerResetText);
      final processorReset = requireOne(schedule, processorResetText);
      final processPass = requireOne(schedule, processPassText);
      expect(resamplerReset, lessThan(processPass),
          reason: 'resampler.reset() must run before process() so the first '
              'post-pause block is resampled with step back at 1.0');
      expect(processorReset, lessThan(processPass),
          reason: 'processor.reset() must run before process() so the first '
              'post-pause block is not shipped through the stale lookahead/'
              'AGC/gate/limiter state from before the pause');
    });

    test('resetQueueAccounting stays before scheduleBuffer (坑 22/23)', () {
      final accountingOffsets = allOffsets(schedule, queueAccountingText);
      expect(accountingOffsets, isNotEmpty);
      final scheduleBuffer = requireOne(schedule, scheduleBufferText);
      // Two occurrences are legitimate: the long-pause block and the
      // first-buffer branch. Every occurrence must precede scheduleBuffer.
      for (final offset in accountingOffsets) {
        expect(offset, lessThan(scheduleBuffer));
      }
    });
  });

  group('engine-restart path keeps the mirrored reset order', () {
    // The comment above the long-pause block promises the block body stays
    // aligned with the restart-success path. finishRestartSuccess cannot call
    // process() itself, so only the relative reset order is pinned here.
    test('finishRestartSuccess resets resampler before processor', () {
      final resamplerReset = requireOne(restart, resamplerResetText);
      final processorReset = requireOne(restart, processorResetText);
      expect(resamplerReset, lessThan(processorReset));
      expect(restart, contains('resetQueueAccounting()'));
    });
  });
}
