// Local-file transcription control paths:
//   * per-chunk stat verification (including single-chunk and exact-multiple
//     files changed during the last upload) and direct reads not stat'ing;
//   * retry of only the current failed chunk, Retry-After and cancellation
//     during backoff;
//   * immediate cancellation of abortable and non-abortable in-flight uploads
//     without waiting for the upload future;
//   * no timer leakage when opening fails.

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
    dir = Directory.systemTemp.createTempSync('anker_asr_control_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
  }

  late final Directory dir;

  File write(String name, List<int> bytes) {
    final file = File(p.join(dir.path, name));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes, flush: true);
    return file;
  }
}

class _GateSpy extends LocalTranscriptionCompletionGate {
  _GateSpy() : super(threshold: Duration.zero, isForeground: false);

  final List<int> _callCounts = <int>[];
  int get calls => _callCounts.length;

  @override
  Future<void> maybeNotify({
    required String fileName,
    required Duration elapsed,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
  }) async {
    _callCounts.add(1);
  }
}

Uint8List _wav16k(int pcmBytes) => buildWav16k(Uint8List(pcmBytes));

Future<LocalTranscriptionFailure> _expectFailure(
  Future<dynamic> future,
  String message,
) async {
  try {
    await future;
  } on LocalTranscriptionFailure catch (error) {
    expect(error.message, message);
    return error;
  }
  fail('expected LocalTranscriptionFailure: $message');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const settings = AsrSettings(chunkSeconds: 1);

  group('LocalPcm16Reader stat discipline', () {
    test('open and verifyUnchanged stat; read does not', () async {
      final temp = _TempDir();
      final file = temp.write('rec.wav', _wav16k(64000));
      final reader = await LocalPcm16Reader.open(file.path);
      addTearDown(reader.close);

      expect(reader.sampleRate, 16000);
      expect(reader.statChecks, 1, reason: 'open stats once to seed the baseline');

      final chunks = <Uint8List>[];
      while (true) {
        final chunk = await reader.read();
        if (chunk == null) break;
        chunks.add(chunk);
      }
      expect(chunks, isNotEmpty);
      expect(reader.statChecks, 1, reason: 'read() must not stat on every call');

      await reader.verifyUnchanged();
      expect(reader.statChecks, 2);

      file.writeAsBytesSync(
        Uint8List(200),
        mode: FileMode.append,
        flush: true,
      );
      await _expectFailure(
        reader.verifyUnchanged(),
        '文件在转写期间发生变化',
      );
      expect(reader.statChecks, 3);
    });

    test('opening failure leaks no poll timer', () async {
      final temp = _TempDir();
      final probe = TimerProbe();
      addTearDown(probe.cancelAll);

      await expectLater(
        probe.run(
          () => LocalTranscriptionService(
            cancelPollInterval: const Duration(milliseconds: 10),
          ).transcribe(
            path: p.join(temp.dir.path, 'missing.wav'),
            settings: settings,
            upload: (_) async => 'never',
          ),
        ),
        throwsA(isA<FileSystemException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(probe.activeTimers, isEmpty);
    });
  });

  group('last-chunk mutation is fail-closed', () {
    test('single-chunk file appended during its upload fails and skips the gate', () async {
      final temp = _TempDir();
      final file = temp.write('single.wav', _wav16k(32000));
      final gate = _GateSpy();
      final uploads = <int>[];

      await _expectFailure(
        LocalTranscriptionService(completionGate: gate).transcribe(
          path: file.path,
          settings: settings,
          upload: (wav) async {
            uploads.add(wav.length);
            file.writeAsBytesSync(
              Uint8List(200),
              mode: FileMode.append,
              flush: true,
            );
            return '旧文本';
          },
        ),
        '文件在转写期间发生变化',
      );
      expect(uploads, [44 + 32000]);
      expect(gate.calls, 0);
    });

    test('exact-multiple file replaced during its last upload fails and skips the gate', () async {
      final temp = _TempDir();
      final file = temp.write('multiple.wav', _wav16k(64000));
      final gate = _GateSpy();
      final uploads = <int>[];

      await _expectFailure(
        LocalTranscriptionService(completionGate: gate).transcribe(
          path: file.path,
          settings: settings,
          upload: (wav) async {
            uploads.add(wav.length);
            if (uploads.length == 2) {
              file.writeAsBytesSync(_wav16k(32000), flush: true);
            }
            return '片段${uploads.length}';
          },
        ),
        '文件在转写期间发生变化',
      );
      expect(uploads, [44 + 32000, 44 + 32000]);
      expect(gate.calls, 0);
    });
  });

  group('LocalTranscriptionService retry', () {
    test('transient failure retries only the failed chunk, not earlier chunks', () async {
      final temp = _TempDir();
      final file = temp.write('retry.wav', _wav16k(40000));
      final lengths = <int>[];
      var calls = 0;
      final policy = const AsrRetryPolicy(
        maxAttempts: 3,
        baseDelay: Duration(milliseconds: 5),
        maxDelay: Duration(milliseconds: 20),
      );

      final text = await LocalTranscriptionService(retryPolicy: policy).transcribe(
        path: file.path,
        settings: settings,
        upload: (wav) async {
          calls++;
          lengths.add(wav.length);
          if (calls == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.network,
              'connection reset',
            );
          }
          if (calls == 2) return '第一块';
          return '尾块';
        },
      );

      expect(text, '第一块尾块');
      expect(calls, 3);
      expect(lengths, [44 + 32000, 44 + 32000, 44 + 8000]);
    });

    test('exhausted 5xx preserves the failure message; auth is not retried', () async {
      final temp = _TempDir();
      final file = temp.write('fail.wav', _wav16k(32000));
      final policy = const AsrRetryPolicy(
        maxAttempts: 3,
        baseDelay: Duration(milliseconds: 5),
        maxDelay: Duration(milliseconds: 20),
      );

      var calls = 0;
      await _expectFailure(
        LocalTranscriptionService(retryPolicy: policy).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            calls++;
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 500',
              statusCode: 500,
            );
          },
        ),
        'HTTP 500',
      );
      expect(calls, 3);

      var authCalls = 0;
      await _expectFailure(
        LocalTranscriptionService(retryPolicy: policy).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            authCalls++;
            throw const AsrTransportException(
              AsrTransportFailure.auth,
              'bad key',
              statusCode: 401,
            );
          },
        ),
        'bad key',
      );
      expect(authCalls, 1);
    });

    test('429 Retry-After controls the retry delay', () async {
      final temp = _TempDir();
      final file = temp.write('429.wav', _wav16k(32000));
      var calls = 0;
      final policy = const AsrRetryPolicy(
        maxAttempts: 3,
        baseDelay: Duration(milliseconds: 1),
        maxDelay: Duration(milliseconds: 5),
        maxRetryAfter: Duration(seconds: 1),
      );
      final stopwatch = Stopwatch()..start();

      final text = await LocalTranscriptionService(retryPolicy: policy).transcribe(
        path: file.path,
        settings: settings,
        upload: (_) async {
          calls++;
          if (calls == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 429',
              statusCode: 429,
              retryAfter: Duration(milliseconds: 40),
            );
          }
          return 'ok';
        },
      );
      stopwatch.stop();

      expect(text, 'ok');
      expect(calls, 2);
      expect(stopwatch.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 35)));
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('cancel during a long Retry-After backoff returns quickly and leaks no timer', () async {
      final temp = _TempDir();
      final file = temp.write('backoff.wav', _wav16k(32000));
      var attempts = 0;
      var cancelled = false;
      final probe = TimerProbe();
      addTearDown(probe.cancelAll);

      late Future<String> pending;
      probe.run(() {
        pending = LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(
            maxAttempts: 3,
            baseDelay: Duration(milliseconds: 10),
            maxDelay: Duration(milliseconds: 50),
          ),
          cancelPollInterval: const Duration(milliseconds: 10),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            attempts++;
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 429',
              statusCode: 429,
              retryAfter: Duration(seconds: 5),
            );
          },
          isCancelled: () => cancelled,
        );
      });
      await waitUntil(
        () => attempts == 1,
        timeout: const Duration(seconds: 1),
        reason: 'first attempt failed',
      );

      final stopwatch = Stopwatch()..start();
      cancelled = true;
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(attempts, 1, reason: 'cancellation must not start another attempt');
      expect(probe.activeTimers, isEmpty);
    });
  });

  group('in-flight upload cancellation', () {
    test('abortable upload receives an abort token that is aborted immediately', () async {
      final temp = _TempDir();
      final file = temp.write('abortable.wav', _wav16k(32000));
      final captured = <AsrRequestAbort?>[];
      final uploadStarted = Completer<void>();
      final hanging = Completer<String>();
      final cancel = Completer<void>();
      final probe = TimerProbe();
      addTearDown(() {
        if (!hanging.isCompleted) hanging.complete('late');
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        Future<String> abortable(List<int> wav, {AsrRequestAbort? abort}) {
          captured.add(abort);
          if (!uploadStarted.isCompleted) uploadStarted.complete();
          return hanging.future;
        }

        pending = LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
          cancelPollInterval: const Duration(milliseconds: 10),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: abortable,
          cancelSignal: cancel.future,
        );
      });
      await uploadStarted.future.timeout(const Duration(seconds: 2));

      expect(captured, hasLength(1));
      expect(captured.single, isA<AsrRequestAbort>());
      expect(captured.single!.isAborted, isFalse);

      final stopwatch = Stopwatch()..start();
      cancel.complete();
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(captured.single!.isAborted, isTrue);
      expect(probe.activeTimers, isEmpty);

      hanging.completeError(StateError('late upload error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test('non-abortable upload is raced with cancellation and does not block', () async {
      final temp = _TempDir();
      final file = temp.write('plain.wav', _wav16k(32000));
      final uploadStarted = Completer<void>();
      final hanging = Completer<String>();
      final cancel = Completer<void>();
      final probe = TimerProbe();
      addTearDown(() {
        if (!hanging.isCompleted) hanging.complete('late');
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        pending = LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
          cancelPollInterval: const Duration(milliseconds: 10),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) {
            if (!uploadStarted.isCompleted) uploadStarted.complete();
            return hanging.future;
          },
          cancelSignal: cancel.future,
        );
      });
      await uploadStarted.future.timeout(const Duration(seconds: 2));

      final stopwatch = Stopwatch()..start();
      cancel.complete();
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(probe.activeTimers, isEmpty);

      hanging.completeError(StateError('late upload error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
  });
}
