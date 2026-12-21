// Hardening coverage for LocalTranscriptionService cancellation and retry:
// a synchronous abort inside the upload callback takes the pre-cancelled
// raceUpload branch with a late error swallowed, and Retry-After: 0 retries
// without creating any timer.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/state/asr_local_notification.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart' show waitUntil;
import '../support/timer_probe.dart';

class _TempDir {
  _TempDir() {
    dir = Directory.systemTemp.createTempSync('anker_local_hardening_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
  }

  late final Directory dir;

  File write(String name, List<int> bytes) {
    final file = File(p.join(dir.path, name));
    file.writeAsBytesSync(bytes, flush: true);
    return file;
  }
}

class _GateSpy extends LocalTranscriptionCompletionGate {
  _GateSpy() : super(threshold: Duration.zero, isForeground: false);

  final List<int> calls = <int>[];

  @override
  Future<void> maybeNotify({
    required String fileName,
    required Duration elapsed,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
  }) async {
    calls.add(1);
  }
}

Uint8List _wav16k(int pcmBytes) => buildWav16k(Uint8List(pcmBytes));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const settings = AsrSettings(chunkSeconds: 1);

  test(
    'upload callback aborting synchronously cancels immediately and swallows a late error',
    () async {
      final temp = _TempDir();
      final file = temp.write('abort_in_callback.wav', _wav16k(32000));
      final gate = _GateSpy();
      final probe = TimerProbe();
      final progress = <({int chunks, double fraction})>[];
      final captured = <AsrRequestAbort?>[];
      final hanging = Completer<String>();
      addTearDown(() {
        if (!hanging.isCompleted) hanging.complete('late');
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        Future<String> abortable(List<int> wav, {AsrRequestAbort? abort}) {
          captured.add(abort);
          // The upload callback aborts the shared token before returning.
          abort!.abort();
          return hanging.future;
        }

        pending = LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(maxAttempts: 2),
          completionGate: gate,
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: abortable,
          onProgress: (chunks, fraction) {
            progress.add((chunks: chunks, fraction: fraction));
          },
        );
      });

      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      expect(captured, hasLength(1));
      expect(captured.single, isA<AsrRequestAbort>());
      expect(captured.single!.isAborted, isTrue);
      expect(progress, isEmpty);
      expect(gate.calls, isEmpty);
      expect(probe.activeTimers, isEmpty);
      expect(probe.created, 0, reason: 'pre-cancel path must not arm timers');

      // A late failure on the returned future was already consumed by
      // raceUpload and must not escape to the zone. Pump the event queue
      // deterministically so the late error's continuation runs.
      hanging.completeError(StateError('late upload error'));
      await pumpEventQueue();
      expect(probe.activeTimers, isEmpty);
    },
  );

  test('Retry-After zero still honors the policy base backoff', () async {
    final temp = _TempDir();
    final file = temp.write('retry_zero.wav', _wav16k(32000));
    final gate = _GateSpy();
    final probe = TimerProbe();
    final uploads = <int>[];
    final progress = <({int chunks, double fraction})>[];
    addTearDown(probe.cancelAll);
    final stopwatch = Stopwatch()..start();

    late Future<String> pending;
    probe.run(() {
      pending = LocalTranscriptionService(
        retryPolicy: const AsrRetryPolicy(
          maxAttempts: 2,
          baseDelay: Duration(milliseconds: 20),
          maxDelay: Duration(milliseconds: 20),
        ),
        completionGate: gate,
      ).transcribe(
        path: file.path,
        settings: settings,
        upload: (wav) async {
          uploads.add(wav.length);
          if (uploads.length == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 429',
              statusCode: 429,
              retryAfter: Duration.zero,
            );
          }
          return '零延迟成功';
        },
        onProgress: (chunks, fraction) {
          progress.add((chunks: chunks, fraction: fraction));
        },
      );
    });

    final text = await pending.timeout(const Duration(seconds: 2));
    expect(text, '零延迟成功');
    expect(uploads, <int>[44 + 32000, 44 + 32000]);
    expect(progress, [(chunks: 1, fraction: 1.0)]);
    expect(gate.calls, hasLength(1));
    expect(
      stopwatch.elapsedMilliseconds,
      greaterThanOrEqualTo(15),
      reason: 'max(policy backoff, Retry-After 0) must wait the base delay',
    );
    expect(probe.activeTimers, isEmpty);
    await waitUntil(() => probe.activeTimers.isEmpty, reason: 'settled');
  });

  test('profile whole-file progress coalesces bursts and flushes the final fraction', () async {
    final temp = _TempDir();
    final file = temp.write('whole_progress.wav', _wav16k(3200));
    final probe = TimerProbe();
    addTearDown(probe.cancelAll);
    final updates = <double>[];

    late Future<String> pending;
    probe.run(() {
      pending = const LocalTranscriptionService().transcribeWholeFile(
        path: file.path,
        progressInterval: const Duration(milliseconds: 50),
        onProgress: (_, fraction) => updates.add(fraction),
        onNotice: (_) {},
        run: (pcm16k, {
          required onProgress,
          required isCancelled,
          required verifyUnchanged,
          required onNotice,
        }) async {
          for (var i = 1; i <= 20; i++) {
            onProgress(i / 20);
          }
          await verifyUnchanged();
          return '合并成功';
        },
      );
    });

    final text = await pending.timeout(const Duration(seconds: 2));
    expect(text, '合并成功');
    expect(updates, isNotEmpty);
    expect(updates.last, 1.0);
    expect(
      updates.length,
      lessThan(10),
      reason: 'rapid progress callbacks are coalesced into one trailing update',
    );
    expect(probe.activeTimers, isEmpty);
  });

}
