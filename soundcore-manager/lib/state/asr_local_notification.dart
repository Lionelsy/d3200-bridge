import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import '../l10n/app_l10n.dart';
import '../platform/system_notification.dart';

/// Signature of the in-app notification entry point.
///
/// Matches [SystemNotifications.notify] exactly so the tear-off can be passed
/// directly as [LocalTranscriptionCompletionGate.notifier].
typedef LocalTranscriptionNotifier =
    Future<void> Function(
      AppNotificationKind kind, {
      String? title,
      String? body,
      String? reason,
      bool background,
      Duration? elapsed,
      bool Function()? isCancelled,
    });

/// Decides whether a finished local transcription deserves a completion alert.
///
/// Rules: only background runs longer than [threshold] notify, the file name is
/// passed as a basename, the alert is always sent with `background: true` and
/// the elapsed duration, and waiting for delivery is bounded by
/// [notifyTimeout] and interrupted by cancellation. Failure to notify never
/// breaks the transcription result.
@immutable
class LocalTranscriptionCompletionGate {
  const LocalTranscriptionCompletionGate({
    this.threshold = const Duration(seconds: 30),
    this.isForeground,
    this.notifier,
    this.notifyTimeout = const Duration(seconds: 2),
  });

  /// Runs longer than this are eligible; exactly equal does not notify.
  final Duration threshold;

  /// Whether the app is foregrounded. When null the widget binding lifecycle
  /// state is used: `resumed` or unknown counts as foreground.
  final bool? isForeground;

  /// Delivery function; defaults to [SystemNotifications.instance.notify].
  final LocalTranscriptionNotifier? notifier;

  /// Upper bound on how long the gate waits for delivery.
  final Duration notifyTimeout;

  bool _isForegroundNow() {
    final override = isForeground;
    if (override != null) return override;
    try {
      final state = WidgetsBinding.instance.lifecycleState;
      return state == null || state == AppLifecycleState.resumed;
    } catch (_) {
      return true;
    }
  }

  Future<void> maybeNotify({
    required String fileName,
    required Duration elapsed,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
  }) async {
    try {
      if (elapsed <= threshold) return;
      if (isCancelled?.call() ?? false) return;
      if (_isForegroundNow()) return;
      if (isCancelled?.call() ?? false) return;
      final send = notifier ?? SystemNotifications.instance.notify;
      final name = p.basename(fileName);
      final l = AppL10n.current;
      final body = l.asrLocalTranscriptionDoneBody(
        name,
        _formatElapsed(elapsed, l),
      );
      var cancelObserved = false;
      if (cancelSignal != null) {
        unawaited(
          cancelSignal.then<void>(
            (_) {
              cancelObserved = true;
            },
            onError: (Object _, StackTrace _) {
              cancelObserved = true;
            },
          ),
        );
      }
      bool cancelledNow() {
        try {
          return (isCancelled?.call() ?? false) || cancelObserved;
        } catch (_) {
          return true;
        }
      }

      final sendDone = Completer<void>();
      Future<void>.sync(
        () => send(
          AppNotificationKind.transcriptionDone,
          title: l.noticeTranscriptionDoneTitle,
          body: body,
          background: true,
          elapsed: elapsed,
          isCancelled: cancelledNow,
        ),
      ).then<void>(
        (_) {
          if (!sendDone.isCompleted) sendDone.complete();
        },
        onError: (Object error, StackTrace stack) {
          debugPrint('[Notifications] transcriptionDone failed');
          if (!sendDone.isCompleted) sendDone.complete();
        },
      );
      await _waitForSend(sendDone.future, cancelSignal);
    } catch (_) {
      debugPrint('[Notifications] transcriptionDone failed');
    }
  }

  /// Waits for delivery or [notifyTimeout], whichever comes first; a
  /// [cancelSignal] completing (normally or with an error) ends the wait too.
  Future<void> _waitForSend(
    Future<void> sendDone,
    Future<void>? cancelSignal,
  ) {
    final finished = Completer<void>();
    var settled = false;
    Timer? timer;
    void finish() {
      if (settled) return;
      settled = true;
      timer?.cancel();
      if (!finished.isCompleted) finished.complete();
    }

    timer = Timer(notifyTimeout, finish);
    sendDone.then<void>(
      (_) => finish(),
      onError: (Object _, StackTrace _) => finish(),
    );
    if (cancelSignal != null) {
      cancelSignal.then<void>(
        (_) => finish(),
        onError: (Object _, StackTrace _) => finish(),
      );
    }
    return finished.future;
  }

  static String _formatElapsed(Duration elapsed, AppLocalizations l) {
    final seconds = elapsed.inSeconds;
    if (seconds < 60) return l.asrLocalElapsedSeconds(seconds);
    return l.asrLocalElapsedMinutesSeconds(seconds ~/ 60, seconds % 60);
  }
}
