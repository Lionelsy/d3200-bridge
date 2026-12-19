// Adversarial local transcription and completion-notification coverage:
//   * default gate lifecycle filtering (resumed vs paused/hidden);
//   * synchronous/asynchronous notifier failures returning immediately without
//     leaving timeout timers, pre-completed cancel signals, concurrent gate
//     calls isolating their cancellation signals and timers, late cancel
//     signals, overlong filenames and disabled notification switches;
//   * service-level cancellation exceptions, in-flight cancel followed by a
//     late retryable error, identical retry bytes, chunk exhaustion stopping
//     later chunks, oversized Retry-After failing fast, abortable uploads
//     aborted by an erroring cancel signal, pre-cancelled jobs, multi-chunk
//     progress cancellation, last-chunk truncation and extension lookups.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_local_notification.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart' show waitUntil;
import '../support/timer_probe.dart';

class _TempDir {
  _TempDir() {
    dir = Directory.systemTemp.createTempSync('anker_asr_adv_control_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
  }

  late final Directory dir;

  String path(String name) => p.join(dir.path, name);

  File write(String name, List<int> bytes) {
    final file = File(path(name));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes, flush: true);
    return file;
  }
}

Uint8List _wav16k(int pcmBytes) => buildWav16k(Uint8List(pcmBytes));

Uint8List _wav16kPattern(int pcmBytes) => buildWav16k(
  List<int>.generate(pcmBytes, (i) => (i * 31 + (i >> 8)) & 0xFF),
);

class _RecordingSink extends SystemNotificationSink {
  final List<AppNotification> sent = <AppNotification>[];

  @override
  Future<bool> send(AppNotification notification) async {
    sent.add(notification);
    return true;
  }
}

class _CapturedCall {
  const _CapturedCall({
    required this.kind,
    required this.title,
    required this.body,
    required this.reason,
    required this.background,
    required this.elapsed,
  });

  final AppNotificationKind kind;
  final String? title;
  final String? body;
  final String? reason;
  final bool background;
  final Duration? elapsed;
}

class _RecordingNotifier {
  final List<_CapturedCall> calls = <_CapturedCall>[];
  Object? asyncError;
  bool throwSync = false;
  Completer<void>? hang;

  Future<void> call(
    AppNotificationKind kind, {
    String? title,
    String? body,
    String? reason,
    bool background = false,
    Duration? elapsed,
    bool Function()? isCancelled,
  }) {
    calls.add(
      _CapturedCall(
        kind: kind,
        title: title,
        body: body,
        reason: reason,
        background: background,
        elapsed: elapsed,
      ),
    );
    if (throwSync) throw StateError('notifier failure');
    final error = asyncError;
    if (error != null) return Future<void>.error(error);
    final pending = hang;
    if (pending != null) return pending.future;
    return Future<void>.value();
  }
}

class _GateSpy extends LocalTranscriptionCompletionGate {
  _GateSpy()
    : super(
        threshold: Duration.zero,
        isForeground: false,
        notifier: _noopNotifier,
      );

  final List<int> _callCounts = <int>[];
  int get calls => _callCounts.length;
  final List<({String fileName, Duration elapsed, bool hasCancelSignal})>
  recorded = <({String fileName, Duration elapsed, bool hasCancelSignal})>[];

  static Future<void> _noopNotifier(
    AppNotificationKind kind, {
    String? title,
    String? body,
    String? reason,
    bool background = false,
    Duration? elapsed,
    bool Function()? isCancelled,
  }) async {}

  @override
  Future<void> maybeNotify({
    required String fileName,
    required Duration elapsed,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
  }) async {
    _callCounts.add(1);
    recorded.add((
      fileName: fileName,
      elapsed: elapsed,
      hasCancelSignal: cancelSignal != null,
    ));
  }
}

class _StubDecoder implements PcmFrameDecoder {
  int calls = 0;

  @override
  Uint8List? decodeFrame(Uint8List frame) {
    calls++;
    return Uint8List(1920);
  }

  @override
  void dispose() {}
}

/// Puts the binding into [state] through the lifecycle channel.
void _sendLifecycle(AppLifecycleState state) {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  // Direct binding call mirrors how the engine reports lifecycle transitions.
  binding.handleAppLifecycleStateChanged(state);
}

Future<void> _expectFailureMessage(
  Future<String> future,
  String message,
) async {
  try {
    final text = await future;
    fail('expected LocalTranscriptionFailure("$message"), got "$text"');
  } on LocalTranscriptionFailure catch (error) {
    expect(error.message, message);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const settings = AsrSettings(chunkSeconds: 1);

  group('completion gate adversarial timing', () {
    test('default gate treats resumed as foreground and paused/hidden as background', () async {
      addTearDown(() => _sendLifecycle(AppLifecycleState.resumed));
      final recorder = _RecordingNotifier();
      final gate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        notifier: recorder.call,
      );

      _sendLifecycle(AppLifecycleState.resumed);
      await gate.maybeNotify(
        fileName: 'rec.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(recorder.calls, isEmpty, reason: 'resumed is foreground');

      _sendLifecycle(AppLifecycleState.paused);
      await gate.maybeNotify(
        fileName: 'rec.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(recorder.calls, hasLength(1));
      expect(recorder.calls.single.background, isTrue);
      expect(recorder.calls.single.elapsed, const Duration(seconds: 31));

      _sendLifecycle(AppLifecycleState.hidden);
      await gate.maybeNotify(
        fileName: 'rec.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(recorder.calls, hasLength(2));
    });

    test('sync and async notifier failures return promptly with no live timer', () async {
      for (final sync in const [true, false]) {
        final probe = TimerProbe();
        addTearDown(probe.cancelAll);
        Future<void> notifier(
          AppNotificationKind kind, {
          String? title,
          String? body,
          String? reason,
          bool background = false,
          Duration? elapsed,
          bool Function()? isCancelled,
        }) {
          if (sync) throw StateError('sync notifier failure');
          return Future<void>.error(StateError('async notifier failure'));
        }

        final gate = LocalTranscriptionCompletionGate(
          threshold: Duration.zero,
          isForeground: false,
          notifier: notifier,
          notifyTimeout: const Duration(seconds: 2),
        );
        final stopwatch = Stopwatch()..start();
        await probe
            .run(
              () => gate.maybeNotify(
                fileName: 'rec.opus',
                elapsed: const Duration(seconds: 31),
              ),
            )
            .timeout(const Duration(seconds: 2));
        stopwatch.stop();

        expect(
          stopwatch.elapsed,
          lessThan(const Duration(milliseconds: 500)),
          reason: 'sync=$sync must not wait for notifyTimeout',
        );
        expect(probe.activeTimers, isEmpty, reason: 'sync=$sync timer cleanup');
      }
    });

    test('pre-completed cancelSignal ends the wait without waiting for notifyTimeout', () async {
      final hang = Completer<void>();
      Future<void> notifier(
        AppNotificationKind kind, {
        String? title,
        String? body,
        String? reason,
        bool background = false,
        Duration? elapsed,
        bool Function()? isCancelled,
      }) => hang.future;
      final gate = LocalTranscriptionCompletionGate(
        threshold: Duration.zero,
        isForeground: false,
        notifier: notifier,
        notifyTimeout: const Duration(seconds: 2),
      );
      final cancel = Completer<void>()..complete();
      final probe = TimerProbe();
      addTearDown(() {
        if (!hang.isCompleted) hang.completeError(StateError('late'));
        probe.cancelAll();
      });

      final stopwatch = Stopwatch()..start();
      await probe
          .run(
            () => gate.maybeNotify(
              fileName: 'rec.opus',
              elapsed: const Duration(seconds: 31),
              cancelSignal: cancel.future,
            ),
          )
          .timeout(const Duration(seconds: 1));
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(probe.activeTimers, isEmpty);

      hang.completeError(StateError('late notifier error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test('concurrent calls isolate cancellation and timers', () async {
      final completers = <Completer<void>>[];
      Future<void> notifier(
        AppNotificationKind kind, {
        String? title,
        String? body,
        String? reason,
        bool background = false,
        Duration? elapsed,
        bool Function()? isCancelled,
      }) {
        final completer = Completer<void>();
        completers.add(completer);
        return completer.future;
      }

      final gate = LocalTranscriptionCompletionGate(
        threshold: Duration.zero,
        isForeground: false,
        notifier: notifier,
        notifyTimeout: const Duration(seconds: 2),
      );
      final cancelA = Completer<void>();
      final cancelB = Completer<void>();
      final probe = TimerProbe();
      addTearDown(() {
        for (final completer in completers) {
          if (!completer.isCompleted) {
            completer.completeError(StateError('late'));
          }
        }
        if (!cancelA.isCompleted) cancelA.complete();
        if (!cancelB.isCompleted) cancelB.complete();
        probe.cancelAll();
      });

      late Future<void> first;
      late Future<void> second;
      probe.run(() {
        first = gate.maybeNotify(
          fileName: 'a.opus',
          elapsed: const Duration(seconds: 31),
          cancelSignal: cancelA.future,
        );
        second = gate.maybeNotify(
          fileName: 'b.opus',
          elapsed: const Duration(seconds: 31),
          cancelSignal: cancelB.future,
        );
      });
      await waitUntil(
        () => completers.length == 2,
        timeout: const Duration(seconds: 1),
        reason: 'both notifiers entered',
      );
      var secondDone = false;
      unawaited(second.then((_) => secondDone = true));

      final stopwatch = Stopwatch()..start();
      cancelA.complete();
      await first.timeout(const Duration(seconds: 1));
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        secondDone,
        isFalse,
        reason: 'cancelling one call must not end the other',
      );

      cancelB.complete();
      await second.timeout(const Duration(seconds: 1));
      expect(secondDone, isTrue);

      for (final completer in completers) {
        completer.completeError(StateError('late notifier'));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(probe.activeTimers, isEmpty);
    });

    test('cancelSignal arriving after a completed notification leaves the gate reusable', () async {
      final recorder = _RecordingNotifier();
      final gate = LocalTranscriptionCompletionGate(
        threshold: Duration.zero,
        isForeground: false,
        notifier: recorder.call,
        notifyTimeout: const Duration(seconds: 2),
      );
      final cancel = Completer<void>();
      final probe = TimerProbe();
      addTearDown(probe.cancelAll);

      await probe.run(
        () => gate.maybeNotify(
          fileName: 'first.opus',
          elapsed: const Duration(seconds: 31),
          cancelSignal: cancel.future,
        ),
      );
      expect(recorder.calls, hasLength(1));

      cancel.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await probe.run(
        () => gate.maybeNotify(
          fileName: 'second.opus',
          elapsed: const Duration(seconds: 31),
        ),
      );
      expect(recorder.calls, hasLength(2));
      expect(probe.activeTimers, isEmpty);
    });

    test('overlong filename is truncated by the notification layer without throwing', () async {
      final sink = _RecordingSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
      );
      final gate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: false,
        notifier: notifications.notify,
      );
      final longName = '${'n' * 700}.opus';

      await gate.maybeNotify(
        fileName: longName,
        elapsed: const Duration(seconds: 31),
      );
      expect(sink.sent, hasLength(1));
      final sent = sink.sent.single;
      expect(sent.kind, AppNotificationKind.transcriptionDone);
      expect(
        sent.title.runes.length,
        lessThanOrEqualTo(SystemNotifications.maximumTitleScalars),
      );
      expect(
        sent.body.runes.length,
        lessThanOrEqualTo(SystemNotifications.maximumBodyScalars),
      );
      expect(sent.body.runes, isNotEmpty);
    });

    test('disabled notification switches suppress delivery and cancel their timer', () async {
      for (final settings in const [
        AppSettings(notifyTranscriptionDone: false),
        AppSettings(systemNotificationsEnabled: false),
      ]) {
        final sink = _RecordingSink();
        final notifications = SystemNotifications.test(
          sink: sink,
          settings: () => settings,
        );
        final gate = LocalTranscriptionCompletionGate(
          threshold: const Duration(seconds: 30),
          isForeground: false,
          notifier: notifications.notify,
          notifyTimeout: const Duration(seconds: 2),
        );
        final probe = TimerProbe();
        addTearDown(probe.cancelAll);

        await probe
            .run(
              () => gate.maybeNotify(
                fileName: 'rec.opus',
                elapsed: const Duration(seconds: 31),
              ),
            )
            .timeout(const Duration(seconds: 1));
        expect(sink.sent, isEmpty);
        expect(probe.activeTimers, isEmpty);
      }
    });
  });

  group('service adversarial cancellation and retry', () {
    test('an upload throwing cancellation is not retried and maps to cancelled', () async {
      final temp = _TempDir();
      final file = temp.write('cancel.wav', _wav16k(32000));
      final gate = _GateSpy();
      var calls = 0;

      await expectLater(
        LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(
            maxAttempts: 3,
            baseDelay: Duration(milliseconds: 1),
            maxDelay: Duration(milliseconds: 2),
          ),
          completionGate: gate,
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            calls++;
            throw const AsrRequestCancelledException();
          },
        ),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      expect(calls, 1);
      expect(gate.calls, 0);
    });

    test('in-flight cancellation ignores a late retryable upload failure', () async {
      final temp = _TempDir();
      final file = temp.write('inflight-cancel.wav', _wav16k(32000));
      final gate = _GateSpy();
      final started = Completer<void>();
      final uploadGate = Completer<String>();
      final cancel = Completer<void>();
      final probe = TimerProbe();
      addTearDown(() {
        if (!uploadGate.isCompleted) {
          uploadGate.completeError(StateError('late upload error'));
        }
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        pending = LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(
            maxAttempts: 3,
            baseDelay: Duration(milliseconds: 1),
            maxDelay: Duration(milliseconds: 2),
          ),
          cancelPollInterval: const Duration(milliseconds: 10),
          completionGate: gate,
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) {
            if (!started.isCompleted) started.complete();
            return uploadGate.future;
          },
          cancelSignal: cancel.future,
        );
      });
      await started.future.timeout(const Duration(seconds: 1));

      final stopwatch = Stopwatch()..start();
      cancel.complete();
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(gate.calls, 0);
      expect(probe.activeTimers, isEmpty);

      uploadGate.completeError(
        const AsrTransportException(
          AsrTransportFailure.http,
          'HTTP 429',
          statusCode: 429,
          retryAfter: Duration(seconds: 5),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(gate.calls, 0);
      expect(probe.activeTimers, isEmpty);
    });

    test('retries resend identical bytes for the failed chunk only', () async {
      final temp = _TempDir();
      final file = temp.write('retry-bytes.wav', _wav16kPattern(72000));
      final gate = _GateSpy();
      final wavs = <List<int>>[];
      var calls = 0;

      final text = await LocalTranscriptionService(
        retryPolicy: const AsrRetryPolicy(
          maxAttempts: 3,
          baseDelay: Duration(milliseconds: 2),
          maxDelay: Duration(milliseconds: 4),
        ),
        completionGate: gate,
      ).transcribe(
        path: file.path,
        settings: settings,
        upload: (wav) async {
          calls++;
          wavs.add(List<int>.from(wav));
          if (calls == 1) return '第一块';
          if (calls == 2 || calls == 3) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 503',
              statusCode: 503,
            );
          }
          if (calls == 4) return '第二块';
          return '尾块';
        },
      );

      expect(text, '第一块第二块尾块');
      expect(calls, 5);
      expect(wavs.map((wav) => wav.length), [
        44 + 32000,
        44 + 32000,
        44 + 32000,
        44 + 32000,
        44 + 8000,
      ]);
      expect(wavs[1], equals(wavs[2]));
      expect(wavs[2], equals(wavs[3]));
      expect(wavs[0], isNot(equals(wavs[1])));
      expect(wavs[3], isNot(equals(wavs[4])));
      expect(gate.calls, 1);
    });

    test('exhausted chunk stops later chunks and skips the gate', () async {
      final temp = _TempDir();
      final file = temp.write('exhausted.wav', _wav16kPattern(96000));
      final gate = _GateSpy();
      final wavs = <List<int>>[];
      var calls = 0;

      await _expectFailureMessage(
        LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(
            maxAttempts: 2,
            baseDelay: Duration(milliseconds: 2),
            maxDelay: Duration(milliseconds: 4),
          ),
          completionGate: gate,
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (wav) async {
            calls++;
            wavs.add(List<int>.from(wav));
            if (calls == 1) return '一';
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 503',
              statusCode: 503,
            );
          },
        ),
        'HTTP 503',
      );

      expect(calls, 3, reason: 'second chunk tried twice, third chunk never sent');
      expect(wavs[1], equals(wavs[2]));
      expect(wavs, hasLength(3));
      expect(gate.calls, 0);
    });

    test('Retry-After above the cap fails fast with one attempt', () async {
      final temp = _TempDir();
      final file = temp.write('long-retry.wav', _wav16k(32000));
      final gate = _GateSpy();
      var calls = 0;

      final stopwatch = Stopwatch()..start();
      await _expectFailureMessage(
        LocalTranscriptionService(completionGate: gate).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            calls++;
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 429',
              statusCode: 429,
              retryAfter: Duration(seconds: 60),
            );
          },
        ),
        'HTTP 429',
      );
      stopwatch.stop();

      expect(calls, 1);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(gate.calls, 0);
    });

    test('cancelSignal completed with an error aborts an abortable upload token', () async {
      final temp = _TempDir();
      final file = temp.write('abortable-error.wav', _wav16k(32000));
      final tokens = <AsrRequestAbort?>[];
      final started = Completer<void>();
      final hang = Completer<String>();
      final cancel = Completer<void>();
      final gate = _GateSpy();
      final probe = TimerProbe();
      addTearDown(() {
        if (!hang.isCompleted) hang.completeError(StateError('late'));
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        Future<String> upload(List<int> wav, {AsrRequestAbort? abort}) {
          tokens.add(abort);
          if (!started.isCompleted) started.complete();
          return hang.future;
        }

        pending = LocalTranscriptionService(
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
          cancelPollInterval: const Duration(milliseconds: 10),
          completionGate: gate,
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: upload,
          cancelSignal: cancel.future,
        );
      });
      await started.future.timeout(const Duration(seconds: 1));
      expect(tokens, hasLength(1));
      expect(tokens.single, isNotNull);
      expect(tokens.single!.isAborted, isFalse);

      final stopwatch = Stopwatch()..start();
      cancel.completeError(StateError('signal failed'));
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(tokens.single!.isAborted, isTrue);
      expect(gate.calls, 0);
      expect(probe.activeTimers, isEmpty);

      hang.completeError(StateError('late upload error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test('already cancelled job uploads nothing and leaks no timer', () async {
      final temp = _TempDir();
      final file = temp.write('pre-cancelled.wav', _wav16k(32000));
      final gate = _GateSpy();
      var uploads = 0;
      final probe = TimerProbe();
      addTearDown(probe.cancelAll);

      await expectLater(
        probe.run(
          () => LocalTranscriptionService(
            cancelPollInterval: const Duration(milliseconds: 10),
            completionGate: gate,
          ).transcribe(
            path: file.path,
            settings: settings,
            upload: (_) async {
              uploads++;
              return 'never';
            },
            isCancelled: () => true,
          ),
        ),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      expect(uploads, 0);
      expect(gate.calls, 0);
      expect(probe.activeTimers, isEmpty);
    });

    test('progress cancellation between full chunks stops before the next upload', () async {
      final temp = _TempDir();
      final file = temp.write('two-chunks.wav', _wav16k(64000));
      final gate = _GateSpy();
      var uploads = 0;
      var cancelled = false;

      await expectLater(
        LocalTranscriptionService(completionGate: gate).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            uploads++;
            return '片段$uploads';
          },
          onProgress: (uploaded, fraction) {
            if (uploaded == 1) cancelled = true;
          },
          isCancelled: () => cancelled,
        ),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      expect(uploads, 1);
      expect(gate.calls, 0);
    });

    test('truncating the file during its last upload fails closed and skips the gate', () async {
      final temp = _TempDir();
      final file = temp.write('truncate.wav', _wav16k(32000));
      final gate = _GateSpy();

      await _expectFailureMessage(
        LocalTranscriptionService(completionGate: gate).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            file.writeAsBytesSync(_wav16k(1000), flush: true);
            return '旧文本';
          },
        ),
        '文件在转写期间发生变化',
      );
      expect(gate.calls, 0);
    });

    test('a sibling opus with a different stem is not used for an ogg path', () async {
      final temp = _TempDir();
      temp.write('3001.ogg', Uint8List(64));
      temp.write('other.opus', Uint8List(320));

      await _expectFailureMessage(
        LocalTranscriptionService().transcribe(
          path: temp.path('3001.ogg'),
          settings: settings,
          upload: (_) async => 'never',
        ),
        '缺少原始 .opus（.ogg 只是播放副本）',
      );
    });

    test('mixed-case ogg finds the same-stem mixed-case opus sibling', () async {
      final temp = _TempDir();
      temp.write('3002.OGG', Uint8List(64));
      temp.write('3002.OpUs', Uint8List(320));
      final decoder = _StubDecoder();
      final uploads = <List<int>>[];

      final text = await LocalTranscriptionService(
        decoderFactory: () => decoder,
      ).transcribe(
        path: temp.path('3002.OGG'),
        settings: settings,
        upload: (wav) async {
          uploads.add(wav);
          return 'ok';
        },
      );

      expect(text, 'ok');
      expect(decoder.calls, 2);
      expect(uploads, hasLength(1));
      expect(uploads.single.length, 44 + 1280);
    });

    test('a disabled transcription notification does not change the result', () async {
      final temp = _TempDir();
      final file = temp.write('notify-off.wav', _wav16k(3200));
      final sink = _RecordingSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(notifyTranscriptionDone: false),
      );
      final gate = LocalTranscriptionCompletionGate(
        threshold: Duration.zero,
        isForeground: false,
        notifier: notifications.notify,
      );

      final text = await LocalTranscriptionService(
        completionGate: gate,
      ).transcribe(
        path: file.path,
        settings: settings,
        upload: (_) async => '你好',
      );
      expect(text, '你好');
      expect(sink.sent, isEmpty);
    });
  });
}
