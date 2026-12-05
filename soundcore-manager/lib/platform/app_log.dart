import 'dart:io';

import 'package:flutter/foundation.dart';

import 'bridge_service.dart';

/// Keeps the raw exception behind a user-facing error where it belongs.
///
/// Every catch that maps an exception to 「一句原因 + 一个动作」 calls this
/// first: debug builds print the original to the console, release builds append
/// it to the shared app/helper log (`Library/Logs/soundcore-bridge.log`, same
/// file and 1 MB rotation as [BridgeService]) so a bug report still has the
/// `PlatformException` code, driver line or OSStatus number. The returned user
/// copy never receives this text.
void logAppError(String context, Object error) {
  final message = '[App] $context: $error';
  debugPrint(message);
  if (!kReleaseMode) return;
  try {
    appendAppLog(BridgeService.instance.logFile, message);
  } catch (_) {
    // Logging must never take the audio/UI path down.
  }
}

/// Appends one timestamped line to [file], rotating it at 1 MB first.
///
/// Separate from [logAppError] so the file behaviour is testable without
/// entering release mode (where the write is actually enabled).
@visibleForTesting
void appendAppLog(File file, String message) {
  file.parent.createSync(recursive: true);
  if (file.existsSync() && file.lengthSync() > 1024 * 1024) {
    file.writeAsStringSync('');
  }
  file.writeAsStringSync(
    '${DateTime.now().toIso8601String()} $message\n',
    mode: FileMode.append,
    flush: true,
  );
}
