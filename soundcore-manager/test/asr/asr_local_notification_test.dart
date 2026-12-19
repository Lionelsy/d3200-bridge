// Local-transcription completion notification: threshold/foreground filtering,
// notification wiring, cancellation while notification waits, and cleanup of
// timers and pending callbacks.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_local_notification.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart' show waitUntil;
import '../support/timer_probe.dart';

class _RecordingSink extends SystemNotificationSink {
  final List<AppNotification> sent = <AppNotification>[];

  @override
  Future<bool> send(AppNotification notification) async {
    sent.add(notification);
    return true;
  }
}

class _BlockingSoundSink extends SystemNotificationSink {
  final List<AppNotification> sent = <AppNotification>[];
  final Completer<void> soundEntered = Completer<void>();
  final Completer<void> soundRelease = Completer<void>();

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    if (!soundEntered.isCompleted) soundEntered.complete();
    await soundRelease.future;
  }

  @override
  Future<bool> send(AppNotification notification) async {
    sent.add(notification);
    return true;
  }
}

class _CapturedNotification {
  const _CapturedNotification({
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
  final List<_CapturedNotification> calls = <_CapturedNotification>[];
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
      _CapturedNotification(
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

class _RecordingGate extends LocalTranscriptionCompletionGate {
  _RecordingGate()
    : super(
        threshold: Duration.zero,
        isForeground: false,
        notifier: _noopNotifier,
      );

  final List<({String fileName, Duration elapsed, bool hasCancelSignal})>
  calls = <({String fileName, Duration elapsed, bool hasCancelSignal})>[];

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
    calls.add((
      fileName: fileName,
      elapsed: elapsed,
      hasCancelSignal: cancelSignal != null,
    ));
  }
}

class _StubbornGate extends LocalTranscriptionCompletionGate {
  _StubbornGate(
    this.entered,
    this.wait,
    _RecordingNotifier recorder,
  ) : super(
        threshold: Duration.zero,
        isForeground: false,
        notifier: recorder.call,
      );

  final Completer<void> entered;
  final Future<void> wait;

  @override
  Future<void> maybeNotify({
    required String fileName,
    required Duration elapsed,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
  }) {
    if (!entered.isCompleted) entered.complete();
    return wait;
  }
}

Future<LocalTranscriptionFailure> _expectFailure(
  Future<String> future,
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

  Directory tempDir() {
    final dir = Directory.systemTemp.createTempSync('anker_asr_notify_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    return dir;
  }

  Uint8List wav16k(int pcmBytes) => buildWav16k(Uint8List(pcmBytes));

  group('LocalTranscriptionCompletionGate decisions', () {
    test('strictly longer than 30 seconds, never at 30 seconds', () async {
      final recorder = _RecordingNotifier();
      final gate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: false,
        notifier: recorder.call,
      );

      await gate.maybeNotify(
        fileName: '2026-rec.opus',
        elapsed: const Duration(seconds: 30),
      );
      expect(recorder.calls, isEmpty);

      await gate.maybeNotify(
        fileName: '2026-rec.opus',
        elapsed: const Duration(milliseconds: 30001),
      );
      expect(recorder.calls, hasLength(1));
      final call = recorder.calls.single;
      expect(call.kind, AppNotificationKind.transcriptionDone);
      expect(call.title, isNotNull);
      expect(call.title!.trim(), isNotEmpty);
      expect(call.body, contains('2026-rec.opus'));
      expect(call.body, isNot(contains('/')));
      expect(call.reason, isNull);
      expect(call.background, isTrue);
      expect(call.elapsed, const Duration(milliseconds: 30001));
    });

    test('foreground runs never notify regardless of duration', () async {
      final recorder = _RecordingNotifier();
      final gate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: true,
        notifier: recorder.call,
      );
      await gate.maybeNotify(
        fileName: 'rec.opus',
        elapsed: const Duration(hours: 1),
      );
      expect(recorder.calls, isEmpty);
    });

    test('isCancelled at entry suppresses the notification', () async {
      final recorder = _RecordingNotifier();
      final gate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: false,
        notifier: recorder.call,
      );
      await gate.maybeNotify(
        fileName: 'rec.opus',
        elapsed: const Duration(seconds: 31),
        isCancelled: () => true,
      );
      expect(recorder.calls, isEmpty);
    });

    test('notifier throw or async error is swallowed', () async {
      final syncRecorder = _RecordingNotifier()..throwSync = true;
      final syncGate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: false,
        notifier: syncRecorder.call,
      );
      await syncGate.maybeNotify(
        fileName: 'rec.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(syncRecorder.calls, hasLength(1));

      final asyncRecorder = _RecordingNotifier()
        ..asyncError = StateError('notifier failed');
      final asyncGate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: false,
        notifier: asyncRecorder.call,
      );
      await asyncGate.maybeNotify(
        fileName: 'rec.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(asyncRecorder.calls, hasLength(1));
    });

    test('hanging notifier returns within notifyTimeout and leaves no timer', () async {
      final recorder = _RecordingNotifier()..hang = Completer<void>();
      final gate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: false,
        notifier: recorder.call,
        notifyTimeout: const Duration(milliseconds: 50),
      );
      final probe = TimerProbe();
      addTearDown(probe.cancelAll);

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

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(recorder.calls, hasLength(1));
      expect(probe.activeTimers, isEmpty, reason: 'notifyTimeout timer must be cancelled');
      recorder.hang!.complete();
    });

    test('cancelSignal completion and error both end the wait and cancel its timer', () async {
      for (final completeWithError in [false, true]) {
        final recorder = _RecordingNotifier()..hang = Completer<void>();
        final gate = LocalTranscriptionCompletionGate(
          threshold: const Duration(seconds: 30),
          isForeground: false,
          notifier: recorder.call,
          notifyTimeout: const Duration(seconds: 2),
        );
        final cancel = Completer<void>();
        final probe = TimerProbe();
        addTearDown(probe.cancelAll);
        addTearDown(() {
          if (!recorder.hang!.isCompleted) recorder.hang!.completeError(StateError('late'));
        });

        final future = probe.run(
          () => gate.maybeNotify(
            fileName: 'rec.opus',
            elapsed: const Duration(seconds: 31),
            cancelSignal: cancel.future,
          ),
        );
        await waitUntil(
          () => recorder.calls.isNotEmpty,
          timeout: const Duration(seconds: 1),
          reason: 'notifier entered (error=$completeWithError)',
        );
        await Future<void>.delayed(Duration.zero);
        final stopwatch = Stopwatch()..start();
        if (completeWithError) {
          cancel.completeError(StateError('cancel signal failed'));
        } else {
          cancel.complete();
        }
        await future.timeout(const Duration(seconds: 1));
        stopwatch.stop();

        expect(
          stopwatch.elapsed,
          lessThan(const Duration(milliseconds: 500)),
          reason: 'cancellation must not wait for notifyTimeout',
        );
        expect(probe.activeTimers, isEmpty, reason: 'notifyTimeout timer cancelled');

        // A late notifier outcome must be swallowed.
        recorder.hang!.completeError(StateError('late notifier'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
  });

  group('SystemNotifications wiring', () {
    test('direct notifier tear-off passes background and elapsed through the gate', () async {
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

      await gate.maybeNotify(
        fileName: 'long.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(sink.sent, hasLength(1));
      expect(sink.sent.single.kind, AppNotificationKind.transcriptionDone);
      expect(sink.sent.single.title, isNotEmpty);
      expect(sink.sent.single.body, contains('long.opus'));

      await gate.maybeNotify(
        fileName: 'short.opus',
        elapsed: const Duration(seconds: 29),
      );
      expect(sink.sent, hasLength(1), reason: '29 s is below the notification gate');

      final foregroundGate = LocalTranscriptionCompletionGate(
        threshold: const Duration(seconds: 30),
        isForeground: true,
        notifier: notifications.notify,
      );
      await foregroundGate.maybeNotify(
        fileName: 'long.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(sink.sent, hasLength(1));
    });

    test('notification layer itself blocks elapsed <= 30s and accepts 31s', () async {
      final sink = _RecordingSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
      );
      final gate = LocalTranscriptionCompletionGate(
        threshold: Duration.zero,
        isForeground: false,
        notifier: notifications.notify,
      );

      await gate.maybeNotify(
        fileName: 'short.opus',
        elapsed: const Duration(seconds: 29),
      );
      expect(
        sink.sent,
        isEmpty,
        reason: 'the notification layer receives elapsed and blocks <= 30 s',
      );

      await gate.maybeNotify(
        fileName: 'long.opus',
        elapsed: const Duration(seconds: 31),
      );
      expect(sink.sent, hasLength(1));
      expect(sink.sent.single.kind, AppNotificationKind.transcriptionDone);
    });

    test('cancellation prevents delivery when the notifier is already in flight', () async {
      final sink = _BlockingSoundSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
      );
      final gate = LocalTranscriptionCompletionGate(
        threshold: Duration.zero,
        isForeground: false,
        notifier: notifications.notify,
        notifyTimeout: const Duration(seconds: 2),
      );
      final cancel = Completer<void>();
      addTearDown(() {
        if (!sink.soundRelease.isCompleted) sink.soundRelease.complete();
      });

      final pending = gate.maybeNotify(
        fileName: 'long-recording.opus',
        elapsed: const Duration(seconds: 31),
        cancelSignal: cancel.future,
      );
      await sink.soundEntered.future.timeout(const Duration(seconds: 1));

      cancel.complete();
      await pending.timeout(const Duration(seconds: 1));

      sink.soundRelease.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        sink.sent,
        isEmpty,
        reason:
            'a cancelled transcription must not present a transcriptionDone alert',
      );
    });

    group('default instance wiring', () {
      late _RecordingSink sink;

      setUp(() {
        sink = _RecordingSink();
        SystemNotifications.debugOverrideInstance(
          SystemNotifications.test(
            sink: sink,
            settings: () => const AppSettings(),
          ),
        );
      });

      tearDown(() {
        SystemNotifications.debugOverrideInstance(null);
      });

      test('null notifier resolves through SystemNotifications.instance', () async {
        const gate = LocalTranscriptionCompletionGate(
          threshold: Duration(seconds: 30),
          isForeground: false,
        );
        await gate.maybeNotify(
          fileName: 'rec.opus',
          elapsed: const Duration(seconds: 31),
        );
        expect(sink.sent, hasLength(1));
        expect(sink.sent.single.kind, AppNotificationKind.transcriptionDone);
        expect(sink.sent.single.title, isNotEmpty);
        expect(sink.sent.single.body, contains('rec.opus'));
        expect(sink.sent.single.body, isNot(contains('/')));
      });
    });
  });

  group('LocalTranscriptionService gate wiring', () {
    test('successful non-empty result calls the gate with basename and elapsed', () async {
      final dir = tempDir();
      final file = File(p.join(dir.path, 'nested', 'rec-2026.wav'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(wav16k(3200), flush: true);
      final gate = _RecordingGate();
      final service = LocalTranscriptionService(completionGate: gate);

      final text = await service.transcribe(
        path: file.path,
        settings: settings,
        upload: (_) async => '你好',
      );

      expect(text, '你好');
      expect(gate.calls, hasLength(1));
      final call = gate.calls.single;
      expect(call.fileName, p.basename(file.path));
      expect(call.fileName, isNot(contains('/')));
      expect(call.elapsed, greaterThanOrEqualTo(Duration.zero));
      expect(call.hasCancelSignal, isTrue);
    });

    test('empty text, failure, cancellation and open failure skip the gate', () async {
      final dir = tempDir();
      final file = File(p.join(dir.path, 'rec.wav'))
        ..writeAsBytesSync(wav16k(3200), flush: true);

      final emptyGate = _RecordingGate();
      final emptyText = await LocalTranscriptionService(
        completionGate: emptyGate,
      ).transcribe(
        path: file.path,
        settings: settings,
        upload: (_) async => '   ',
      );
      expect(emptyText.trim(), isEmpty);
      expect(emptyGate.calls, isEmpty);

      final failureGate = _RecordingGate();
      await _expectFailure(
        LocalTranscriptionService(completionGate: failureGate).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async {
            throw const AsrTransportException(
              AsrTransportFailure.auth,
              'bad key',
              statusCode: 401,
            );
          },
        ),
        'bad key',
      );
      expect(failureGate.calls, isEmpty);

      final cancelGate = _RecordingGate();
      var cancelled = false;
      await expectLater(
        LocalTranscriptionService(completionGate: cancelGate).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async => '你好',
          onProgress: (uploaded, fraction) {
            if (uploaded == 1) cancelled = true;
          },
          isCancelled: () => cancelled,
        ),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      expect(cancelGate.calls, isEmpty);

      final openGate = _RecordingGate();
      await expectLater(
        LocalTranscriptionService(completionGate: openGate).transcribe(
          path: p.join(dir.path, 'missing.wav'),
          settings: settings,
          upload: (_) async => '你好',
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(openGate.calls, isEmpty);
    });

    test('default gate on a short run does not touch SystemNotifications', () async {
      final dir = tempDir();
      final file = File(p.join(dir.path, 'short.wav'))
        ..writeAsBytesSync(wav16k(3200), flush: true);
      final sink = _RecordingSink();
      SystemNotifications.debugOverrideInstance(
        SystemNotifications.test(
          sink: sink,
          settings: () => const AppSettings(),
        ),
      );
      addTearDown(() => SystemNotifications.debugOverrideInstance(null));

      final text = await const LocalTranscriptionService().transcribe(
        path: file.path,
        settings: settings,
        upload: (_) async => '短文本',
      );

      expect(text, '短文本');
      expect(sink.sent, isEmpty);
    });

    test('cancel while a non-responsive gate waits still cancels promptly', () async {
      final dir = tempDir();
      final file = File(p.join(dir.path, 'rec.wav'))
        ..writeAsBytesSync(wav16k(3200), flush: true);
      final entered = Completer<void>();
      final gateWait = Completer<void>();
      final recorder = _RecordingNotifier();
      final gate = _StubbornGate(entered, gateWait.future, recorder);
      var cancelled = false;
      final probe = TimerProbe();
      addTearDown(() {
        if (!gateWait.isCompleted) gateWait.completeError(StateError('late'));
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        pending = LocalTranscriptionService(
          completionGate: gate,
          cancelPollInterval: const Duration(milliseconds: 10),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async => '你好',
          isCancelled: () => cancelled,
        );
      });
      await entered.future.timeout(const Duration(seconds: 2));

      final stopwatch = Stopwatch()..start();
      cancelled = true;
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(recorder.calls, isEmpty);
      expect(probe.activeTimers, isEmpty);

      gateWait.completeError(StateError('late gate error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(recorder.calls, isEmpty);
    });

    test('cancelSignal while a non-responsive gate waits still cancels promptly', () async {
      final dir = tempDir();
      final file = File(p.join(dir.path, 'rec.wav'))
        ..writeAsBytesSync(wav16k(3200), flush: true);
      final entered = Completer<void>();
      final gateWait = Completer<void>();
      final recorder = _RecordingNotifier();
      final gate = _StubbornGate(entered, gateWait.future, recorder);
      final cancel = Completer<void>();
      final probe = TimerProbe();
      addTearDown(() {
        if (!gateWait.isCompleted) gateWait.complete();
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        pending = LocalTranscriptionService(
          completionGate: gate,
          cancelPollInterval: const Duration(milliseconds: 10),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async => '你好',
          cancelSignal: cancel.future,
        );
      });
      await entered.future.timeout(const Duration(seconds: 2));

      final stopwatch = Stopwatch()..start();
      cancel.complete();
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(recorder.calls, isEmpty);
      expect(probe.activeTimers, isEmpty);

      gateWait.completeError(StateError('late gate result'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(recorder.calls, isEmpty);
    });

    test('real gate with hanging notifier cancels, cancels its timer and swallows late errors', () async {
      final dir = tempDir();
      final file = File(p.join(dir.path, 'rec.wav'))
        ..writeAsBytesSync(wav16k(3200), flush: true);
      final notifierCalls = <String>[];
      final completed = <String>[];
      final entered = Completer<void>();
      final release = Completer<void>();
      Future<void> hangingNotifier(
        AppNotificationKind kind, {
        String? title,
        String? body,
        String? reason,
        bool background = false,
        Duration? elapsed,
        bool Function()? isCancelled,
      }) {
        notifierCalls.add(kind.name);
        if (!entered.isCompleted) entered.complete();
        return release.future.then((_) => completed.add('done'));
      }

      final gate = LocalTranscriptionCompletionGate(
        threshold: Duration.zero,
        isForeground: false,
        notifier: hangingNotifier,
        notifyTimeout: const Duration(seconds: 2),
      );
      final cancel = Completer<void>();
      final probe = TimerProbe();
      addTearDown(() {
        if (!release.isCompleted) release.completeError(StateError('late'));
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        pending = LocalTranscriptionService(
          completionGate: gate,
          cancelPollInterval: const Duration(milliseconds: 10),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) async => '你好',
          cancelSignal: cancel.future,
        );
      });
      await entered.future.timeout(const Duration(seconds: 2));
      expect(notifierCalls, hasLength(1));
      expect(completed, isEmpty);

      final stopwatch = Stopwatch()..start();
      cancel.complete();
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(completed, isEmpty);
      expect(probe.activeTimers, isEmpty, reason: 'notifyTimeout timer cancelled');

      release.completeError(StateError('late notifier error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(completed, isEmpty);
    });

    test('cancelSignal completed with an error is treated as cancellation', () async {
      final dir = tempDir();
      final file = File(p.join(dir.path, 'rec.wav'))
        ..writeAsBytesSync(wav16k(3200), flush: true);
      final uploadCalled = Completer<void>();
      final hangingUpload = Completer<String>();
      final cancel = Completer<void>();
      final probe = TimerProbe();
      addTearDown(() {
        if (!hangingUpload.isCompleted) hangingUpload.complete('late');
        probe.cancelAll();
      });

      late Future<String> pending;
      probe.run(() {
        pending = LocalTranscriptionService(
          cancelPollInterval: const Duration(milliseconds: 10),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: (_) {
            if (!uploadCalled.isCompleted) uploadCalled.complete();
            return hangingUpload.future;
          },
          cancelSignal: cancel.future,
        );
      });
      await uploadCalled.future.timeout(const Duration(seconds: 2));

      final stopwatch = Stopwatch()..start();
      cancel.completeError(StateError('cancel signal failed'));
      await expectLater(
        pending.timeout(const Duration(seconds: 2)),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(probe.activeTimers, isEmpty);

      hangingUpload.completeError(StateError('late upload error'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
  });
}
