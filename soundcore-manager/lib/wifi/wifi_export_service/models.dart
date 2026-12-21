part of '../wifi_export_service.dart';

/// SoftAP credentials + endpoint returned by the device after 1A05.
class WifiEndpoint {
  WifiEndpoint({
    required this.ssid,
    required this.password,
    required this.ip,
    required this.port,
  });

  final String ssid;
  final String password;
  final String ip;
  final int port;

  String get displayEndpoint => '$ip:$port';

  @override
  String toString() => 'WifiEndpoint($ssid → $displayEndpoint)';
}

/// User-visible notice after startup recovered an interrupted hotspot session.
enum WifiHotspotRecoveryNotice {
  /// The previous network was restored.
  restored,

  /// The Mac was cleanly disconnected (no previous network / corrupt journal).
  left,
}

enum ExportPhase {
  idle,
  openingSoftAp,
  awaitJoin,
  connectingWs,
  transferring,
  closing,
  leaving,
  done,
  error,
}

/// Structured stage of the hotspot session lifecycle.
///
/// Also carries the final network outcome while [ExportPhase.done] after the
/// export: restored / left / attention.
enum WifiAutoJoinStage {
  /// Waiting for the device SoftAP to come up before the first join attempt.
  starting,

  /// The app is actively associating with the device hotspot.
  joining,

  /// The automatic association succeeded.
  connected,

  /// The export finished and the app is disconnecting the hotspot (L).
  leaving,

  /// The hotspot is gone and the previous network is being restored (R).
  restoring,

  /// The original network was restored.
  restored,

  /// The Mac is cleanly disconnected from the hotspot (S3 / no previous).
  left,

  /// The Mac may still be on the hotspot or the network needs attention.
  attention,
}

class ExportProgress {
  const ExportProgress({
    this.phase = ExportPhase.idle,
    this.message = '',
    this.ssid,
    this.password,
    this.endpoint,
    this.currentFileId,
    this.currentFileIndex = 0,
    this.totalFiles = 0,
    this.bytesReceived = 0,
    this.bytesExpected = 0,
    this.savedPaths = const [],
    this.error,
    this.autoJoinStage,
    this.verifyingIntegrity = false,
  });

  final ExportPhase phase;
  final String message;
  final String? ssid;
  final String? password;
  final WifiEndpoint? endpoint;
  final int? currentFileId;
  final int currentFileIndex;
  final int totalFiles;
  final int bytesReceived;
  final int bytesExpected;
  final List<String> savedPaths;
  final String? error;

  /// Automatic hotspot-join stage while [phase] is [ExportPhase.awaitJoin].
  ///
  /// Null for a manual joinable prompt and for every other phase.
  final WifiAutoJoinStage? autoJoinStage;

  /// True when [message] is the integrity-verification placeholder rather
  /// than a separate detail line, so the UI must not repeat it below the
  /// verification headline.
  final bool verifyingIntegrity;

  double get fileFraction {
    if (bytesExpected <= 0) return 0;
    return (bytesReceived / bytesExpected).clamp(0.0, 1.0);
  }

  double get batchFraction {
    if (totalFiles <= 0) return 0;
    final done = currentFileIndex.clamp(0, totalFiles);
    final partial = fileFraction / totalFiles;
    return ((done / totalFiles) + partial).clamp(0.0, 1.0);
  }

  ExportProgress copyWith({
    ExportPhase? phase,
    String? message,
    String? ssid,
    String? password,
    WifiEndpoint? endpoint,
    int? currentFileId,
    int? currentFileIndex,
    int? totalFiles,
    int? bytesReceived,
    int? bytesExpected,
    List<String>? savedPaths,
    String? error,
    bool clearError = false,
    WifiAutoJoinStage? autoJoinStage,
    bool clearAutoJoinStage = false,
    bool? verifyingIntegrity,
  }) {
    return ExportProgress(
      phase: phase ?? this.phase,
      message: message ?? this.message,
      ssid: ssid ?? this.ssid,
      password: password ?? this.password,
      endpoint: endpoint ?? this.endpoint,
      currentFileId: currentFileId ?? this.currentFileId,
      currentFileIndex: currentFileIndex ?? this.currentFileIndex,
      totalFiles: totalFiles ?? this.totalFiles,
      bytesReceived: bytesReceived ?? this.bytesReceived,
      bytesExpected: bytesExpected ?? this.bytesExpected,
      savedPaths: savedPaths ?? this.savedPaths,
      error: clearError ? null : (error ?? this.error),
      autoJoinStage: clearAutoJoinStage
          ? null
          : (autoJoinStage ?? this.autoJoinStage),
      verifyingIntegrity: verifyingIntegrity ?? this.verifyingIntegrity,
    );
  }
}

enum _WaitKind { value, error, timeout, cancelled }

class _WaitOutcome<T> {
  const _WaitOutcome.value(this.value) : kind = _WaitKind.value, error = null;

  const _WaitOutcome.error(this.error) : kind = _WaitKind.error, value = null;

  const _WaitOutcome.timeout()
    : kind = _WaitKind.timeout,
      value = null,
      error = null;

  const _WaitOutcome.cancelled()
    : kind = _WaitKind.cancelled,
      value = null,
      error = null;

  final _WaitKind kind;
  final T? value;
  final Object? error;
}

class _JoinOutcome {
  const _JoinOutcome.status(this.status)
    : cancelled = false,
      timedOut = false,
      failed = false;

  const _JoinOutcome.cancelled()
    : status = null,
      cancelled = true,
      timedOut = false,
      failed = false;

  const _JoinOutcome.timeout()
    : status = null,
      cancelled = false,
      timedOut = true,
      failed = false;

  const _JoinOutcome.failed()
    : status = null,
      cancelled = false,
      timedOut = false,
      failed = true;

  final WifiAutoJoinStatus? status;
  final bool cancelled;
  final bool timedOut;
  final bool failed;
}

class FileHeadInfo {
  FileHeadInfo({
    required this.fileId,
    required this.fileSize,
    this.errorCode = 0,
    this.hasKeys = false,
  });

  final int fileId;
  final int fileSize;
  final int errorCode;
  final bool hasKeys;

  /// From full frame: timestamp @9, size @13, error @95 when long enough.
  factory FileHeadInfo.parse(DecodedPacket p) {
    final raw = p.raw;
    if (raw.length < 17) {
      return FileHeadInfo(fileId: 0, fileSize: 0, errorCode: -1);
    }
    final fileId = readU32Le(raw, 9);
    final fileSize = readU32Le(raw, 13);
    var err = 0;
    if (raw.length > 95) {
      err = raw[95] & 0xFF;
    }
    return FileHeadInfo(
      fileId: fileId,
      fileSize: fileSize,
      errorCode: err,
      hasKeys: raw.length >= 97,
    );
  }

  @override
  String toString() =>
      'FileHeadInfo(id=$fileId, size=$fileSize, err=$errorCode, keys=$hasKeys)';
}
