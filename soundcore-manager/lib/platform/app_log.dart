import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'bridge_service.dart';

/// Keeps the raw exception behind a user-facing error where it belongs.
///
/// Every catch that maps an exception to 「一句原因 + 一个动作」 calls this
/// first: debug builds print the original to the console, release builds queue
/// it for the shared app/helper log (`Library/Logs/soundcore-bridge.log`, same
/// serialised writer and 1 MB rotation as [BridgeService]) so a bug report
/// still has the `PlatformException` code, driver line or OSStatus number. The
/// returned user copy never receives this text.
void logAppError(String context, Object error) {
  final message = '[App] $context: $error';
  debugPrint(message);
  if (!kReleaseMode) return;
  try {
    unawaited(appendAppLog(BridgeService.instance.logFile, message));
  } catch (_) {
    // Logging must never take the audio/UI path down.
  }
}

/// Queues one timestamped line for [file] and completes when it is on disk.
///
/// The shared serialised writer ([logFileWriterFor]) appends in call order and
/// rotates a file already larger than 1 MB to `<path>.1` first, so a bug report
/// keeps the session that led up to the problem instead of losing it to a
/// truncation. Kept separate from [logAppError] so tests exercise the file
/// contract without entering release mode.
@visibleForTesting
Future<void> appendAppLog(File file, String message) => logFileWriterFor(file)
    .append('${DateTime.now().toIso8601String()} $message');
