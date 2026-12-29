import 'package:flutter/foundation.dart';

import '../l10n/app_l10n.dart';

/// Visible name of the virtual microphone the bridge plays into.
///
/// The driver publishes the same name as the Bluetooth device; they are two
/// different things (a macOS audio device and a BLE peripheral).
const String virtualMicDeviceName = 'soundcore Work';

/// What the app knows about the PCM → soundcore Work helper.
enum BridgeState { starting, ready, failed }

/// One independently-observable axis of the helper's readiness.
///
/// The helper proves them in different log lines and at very different times
/// (`pcm2blackhole ready:` → engine, `[Bridge] connected to` → TCP,
/// `[Bridge] monitor listening on` → readback), so treating any single line as
/// "the bridge is fine" is exactly the failure mode this model removes.
/// [idle] is the readback monitor's intentional sleep after a fully proven
/// stream has been quiet: it is not a failure, and the helper keeps the
/// engine and TCP link alive while it sleeps.
enum BridgeAxisState { unknown, up, degraded, down, idle }

/// The concrete failure behind [BridgeState.failed].
///
/// Kept so a later generic `helper exited` cannot overwrite the reason the
/// user has to act on (missing driver, engine start failure, TCP refusal, …).
enum BridgeFailureKind {
  none,
  driver,
  deviceId,
  engineStart,
  engineRestart,
  spawn,
  notBundled,
  tcpConnect,
  tcpBind,
  exit,
}

/// Why the readback axis is not up.
///
/// [monitorStale] is the watchdog's own verdict that the tap stopped
/// delivering. It is separated from [monitorIssue] because the watchdog's
/// remedy is an output-engine restart, and `engine restart succeeded` is the
/// only recovery evidence the helper emits for that path (`startMonitor` only
/// logs `monitor listening` when it was not already running). `monitor start
/// failed`/`monitor stopped` are rebuilt by `startMonitor`/`rebindMonitor`,
/// which do log `monitor listening`, so they stay [monitorIssue].
enum ReadbackCause {
  none,
  monitorIssue,
  monitorStale,
  outputSilent,
  permission,
}

/// Built-in copy source for [BridgeHealth.detail].
///
/// The state object stores only the kind (plus an optional argument for the
/// device name); the text is projected in the active locale at read time.
enum _HealthDetailKind {
  driverMissing,
  deviceIdFailed,
  engineStartFailed,
  engineRestartFailed,
  engineRecovered,
  spawnFailed,
  notBundled,
  helperExited,
  tcpConnectFailed,
  tcpBindFailed,
  monitorIssue,
  readbackOk,
  monitorInterrupted,
  outputSilent,
  outputReady,
  readbackIdle,
  permission,
}

/// Built-in copy source for [BridgeHealth.reason].
enum _HealthReasonKind {
  monitorIssue,
  monitorInterrupted,
  outputSilent,
  permission,
  tcpBindFailed,
}

/// Built-in copy source for [BridgeHealth.nextStep].
enum _HealthNextStepKind {
  waitAutoRetry,
  reinstallDriver,
  releasePort,
  checkMic,
  waitAutoRecover,
  reinstallApp,
  logFallback,
  permission,
  tcpBindFailed,
}

/// UI-ready projection of the helper's stderr.
///
/// The helper is a separate process, so the app only learns that the virtual
/// device resolved, that the engine started, that TCP connected, or that the
/// readback tap came up from its log lines. [bridgeHealthFromLogLine] is the
/// single interpreter of those lines; the settings page, the workbench and the
/// menu bar read this value instead of guessing from `isRunning` (which can be
/// true while no audio is written).
@immutable
class BridgeHealth {
  const BridgeHealth._({
    required this.state,
    this.engineAxis = BridgeAxisState.unknown,
    this.tcpAxis = BridgeAxisState.unknown,
    this.readbackAxis = BridgeAxisState.unknown,
    this.lastError,
    this.degraded = false,
    this.failureKind = BridgeFailureKind.none,
    this.readbackCause = ReadbackCause.none,
    this.retrying = false,
    String? detail,
    String? reason,
    String? nextStep,
    _HealthDetailKind? sourceDetailKind,
    String? sourceDetailArg,
    _HealthReasonKind? sourceReasonKind,
    _HealthNextStepKind? sourceNextStepKind,
  }) : _detailOverride = detail,
       _detailKind = sourceDetailKind,
       _detailArg = sourceDetailArg,
       _reasonOverride = reason,
       _reasonKind = sourceReasonKind,
       _nextStepOverride = nextStep,
       _nextStepKind = sourceNextStepKind;

  /// The helper is being spawned (or restarted) and has not reported yet.
  ///
  /// All three axes are unknown: a new process must re-prove every one of them.
  const BridgeHealth.starting() : this._(state: BridgeState.starting);

  /// The helper reported some evidence. [engineAxis], [tcpAxis] and
  /// [readbackAxis] default to `unknown` on purpose: a caller that only knows
  /// one fact must not accidentally claim end-to-end readiness.
  ///
  /// [detail] is the historical diagnostic copy; the UI now renders [reason]
  /// and [nextStep] instead, so an old detail string can never mask an
  /// unconfirmed axis. An explicit [detail]/[reason]/[nextStep] is treated as
  /// already-resolved copy and returned unchanged.
  const BridgeHealth.ready({
    String? detail,
    bool degraded = false,
    BridgeAxisState engineAxis = BridgeAxisState.unknown,
    BridgeAxisState tcpAxis = BridgeAxisState.unknown,
    BridgeAxisState readbackAxis = BridgeAxisState.unknown,
    String? reason,
    String? nextStep,
    BridgeFailureKind failureKind = BridgeFailureKind.none,
    ReadbackCause readbackCause = ReadbackCause.none,
    bool retrying = false,
  }) : this._(
         state: BridgeState.ready,
         detail: detail,
         degraded: degraded,
         engineAxis: engineAxis,
         tcpAxis: tcpAxis,
         readbackAxis: readbackAxis,
         reason: reason,
         nextStep: nextStep,
         failureKind: failureKind,
         readbackCause: readbackCause,
         retrying: retrying,
       );

  /// The helper cannot deliver audio. [detail] is the user-facing hint,
  /// [lastError] the raw helper line (kept for diagnosis, not for the UI).
  /// [reason] defaults to [detail]; [nextStep] defaults to a log hint.
  const BridgeHealth.failed({
    required String detail,
    String? lastError,
    bool degraded = false,
    BridgeAxisState engineAxis = BridgeAxisState.unknown,
    BridgeAxisState tcpAxis = BridgeAxisState.unknown,
    BridgeAxisState readbackAxis = BridgeAxisState.unknown,
    String? reason,
    String? nextStep,
    BridgeFailureKind failureKind = BridgeFailureKind.none,
    ReadbackCause readbackCause = ReadbackCause.none,
    bool retrying = false,
  }) : this._(
         state: BridgeState.failed,
         detail: detail,
         lastError: lastError,
         degraded: degraded,
         engineAxis: engineAxis,
         tcpAxis: tcpAxis,
         readbackAxis: readbackAxis,
         reason: reason,
         nextStep: nextStep,
         failureKind: failureKind,
         readbackCause: readbackCause,
         retrying: retrying,
       );

  /// The app's own loopback PCM listener could not bind its port.
  ///
  /// Another process listening on the same port must not make this instance
  /// look healthy: the helper can only play what this listener accepts, so
  /// the bridge stays failed until the listener binds and recovers. The copy
  /// is kind-projected from the ARB catalog and never carries a retry suffix.
  const BridgeHealth.tcpBindFailed({
    bool retrying = true,
    BridgeAxisState engineAxis = BridgeAxisState.unknown,
    BridgeAxisState tcpAxis = BridgeAxisState.unknown,
    BridgeAxisState readbackAxis = BridgeAxisState.unknown,
  }) : this._(
         state: BridgeState.failed,
         failureKind: BridgeFailureKind.tcpBind,
         retrying: retrying,
         engineAxis: engineAxis,
         tcpAxis: tcpAxis,
         readbackAxis: readbackAxis,
         sourceDetailKind: _HealthDetailKind.tcpBindFailed,
         sourceReasonKind: _HealthReasonKind.tcpBindFailed,
         sourceNextStepKind: _HealthNextStepKind.tcpBindFailed,
       );

  final BridgeState state;

  /// The raw helper stderr line behind a failure, verbatim.
  final String? lastError;

  /// Ready, but missing the readback watchdog (or recovering from an engine
  /// restart). Kept as a compatibility flag; [label] and [endToEndReady] own
  /// the user-facing truth now.
  final bool degraded;

  /// Engine (`pcm2blackhole ready:`, `engine restart …`).
  final BridgeAxisState engineAxis;

  /// Helper → App PCM socket (`[Bridge] connected to`, `could not connect`).
  final BridgeAxisState tcpAxis;

  /// Readback tap / silent-output watchdog (`monitor listening on`, …).
  final BridgeAxisState readbackAxis;

  /// The concrete failure kind, so a generic helper exit keeps the reason.
  final BridgeFailureKind failureKind;

  /// Why readback is not up; `permission` is sticky for the process lifetime.
  final ReadbackCause readbackCause;

  /// Whether the helper has already reported a retry after a failure.
  ///
  /// Structured so retries never stack a suffix and no copy comparison is
  /// needed to keep the earlier failure text.
  final bool retrying;

  final String? _detailOverride;
  final _HealthDetailKind? _detailKind;
  final String? _detailArg;
  final String? _reasonOverride;
  final _HealthReasonKind? _reasonKind;
  final String? _nextStepOverride;
  final _HealthNextStepKind? _nextStepKind;

  bool get isReady => state == BridgeState.ready;
  bool get isFailed => state == BridgeState.failed;
  bool get isDegraded => state == BridgeState.ready && degraded;

  /// True when engine and TCP are up and readback is up or intentionally
  /// asleep. This is the one flag a surface may treat as healthy; a bare
  /// 「正常」 label is still reserved for all three axes being up.
  bool get endToEndReady =>
      state == BridgeState.ready &&
      engineAxis == BridgeAxisState.up &&
      tcpAxis == BridgeAxisState.up &&
      (readbackAxis == BridgeAxisState.up ||
          readbackAxis == BridgeAxisState.idle);

  /// True when a fully proven bridge's readback monitor is intentionally
  /// sleeping while the stream is idle.
  bool get readbackIdle =>
      state == BridgeState.ready && readbackAxis == BridgeAxisState.idle;

  /// The microphone-permission degraded state survives every later ready line
  /// from the same helper process (a new process re-prompts TCC).
  bool get permissionSticky => readbackCause == ReadbackCause.permission;

  /// A surface may explain when the bridge is neither starting nor complete.
  bool get needsExplanation => state != BridgeState.starting && !endToEndReady;

  /// Short user-facing hint, projected in the active locale for built-in
  /// states. An explicit detail passed to a public constructor is treated as
  /// already-resolved copy and returned unchanged.
  ///
  /// Retained for diagnosis/back-compat only — the settings page, Home banner
  /// and menu bar render [reason]/[nextStep].
  String? get detail {
    final override = _detailOverride;
    if (override != null) return override;
    final kind = _detailKind;
    if (kind == null) return null;
    final l = AppL10n.current;
    final base = _localizedDetail(l, kind, _detailArg);
    if (!retrying || _detailIncludesRetrying(kind)) return base;
    final suffix = l.healthRetryingSuffix;
    return AppL10n.isZh ? '$base$suffix' : '$base $suffix';
  }

  /// User-facing cause. Non-null whenever the bridge is not end-to-end ready,
  /// including the cold-start [BridgeState.starting] projection. Surfaces
  /// still suppress starting through [needsExplanation]; the public contract
  /// is simply "not ready ⇒ explain", so a caller never has to special-case
  /// the starting state to get a non-null cause.
  String? get reason {
    final override = _reasonOverride;
    if (override != null) return override;
    final kind = _reasonKind;
    if (kind != null) return _localizedReason(AppL10n.current, kind);
    if (state == BridgeState.starting) return AppL10n.current.healthStarting;
    if (state == BridgeState.failed) return detail;
    if (endToEndReady) return null;
    return _axisReason;
  }

  /// The concrete next action for [reason]; same nullability contract.
  String? get nextStep {
    final override = _nextStepOverride;
    if (override != null) return override;
    final kind = _nextStepKind;
    if (kind != null) return _localizedNextStep(AppL10n.current, kind);
    if (state == BridgeState.starting) {
      return AppL10n.current.healthNextStepWaitStart;
    }
    if (state == BridgeState.failed) {
      return AppL10n.current.homeBridgeNoticeFallback;
    }
    if (endToEndReady) return null;
    return _axisNextStep;
  }

  /// Short label for the 「桥接状态」 row.
  ///
  /// Only an idle readback gets 「正常（空闲）」; a bare 「正常」 is reserved for
  /// all three axes up. Other partial states keep their cause visible as
  /// 「未就绪」/「正常（受限）」 instead of pretending to be fine.
  String get label {
    final l = AppL10n.current;
    switch (state) {
      case BridgeState.starting:
        return l.healthLabelStarting;
      case BridgeState.failed:
        return l.healthLabelFailed;
      case BridgeState.ready:
        if (readbackIdle) return l.healthLabelNormalIdle;
        if (endToEndReady) return l.healthLabelNormal;
        if (engineAxis == BridgeAxisState.up &&
            tcpAxis == BridgeAxisState.up &&
            readbackAxis == BridgeAxisState.degraded) {
          return l.healthLabelNormalLimited;
        }
        return l.healthLabelNotReady;
    }
  }

  /// Compact per-axis line for the settings page.
  String get axisSummary {
    final l = AppL10n.current;
    return l.healthAxisSummary(
      _axisLabel(l, engineAxis),
      _axisLabel(l, tcpAxis),
      _axisLabel(l, readbackAxis),
    );
  }

  String get _axisReason {
    final l = AppL10n.current;
    if (engineAxis != BridgeAxisState.up) return l.healthReasonEngineNotReady;
    if (tcpAxis != BridgeAxisState.up) return l.healthReasonTcpNotReady;
    return l.healthReasonReadbackNotReady;
  }

  String get _axisNextStep {
    final l = AppL10n.current;
    if (engineAxis != BridgeAxisState.up) return l.healthNextStepWaitStart;
    if (tcpAxis != BridgeAxisState.up) return l.healthNextStepCheckPort;
    return l.healthNextStepCheckMic;
  }

  /// Locale-independent identity of the copy source behind [reason].
  ///
  /// Alert dedupe combines it with the state enums so the same failure keeps
  /// one cause across retries and language switches. Built-in copy maps to its
  /// stable kind name; explicit copy is the already-resolved text.
  String get causeIdentity {
    final reasonOverride = _reasonOverride;
    if (reasonOverride != null) return reasonOverride;
    final detailOverride = _detailOverride;
    switch (state) {
      case BridgeState.starting:
        return 'starting';
      case BridgeState.failed:
        final detailKind = _detailKind;
        if (detailKind != null) return 'builtin:${detailKind.name}';
        return detailOverride ?? '';
      case BridgeState.ready:
        final reasonKind = _reasonKind;
        if (reasonKind != null) return 'reason:${reasonKind.name}';
        if (endToEndReady) {
          if (detailOverride != null) return detailOverride;
          final detailKind = _detailKind;
          if (detailKind != null) return 'builtin:${detailKind.name}';
          return 'ready';
        }
        return 'axes:${engineAxis.name},${tcpAxis.name},${readbackAxis.name}';
    }
  }

  @override
  bool operator ==(Object other) =>
      other is BridgeHealth &&
      other.state == state &&
      other.engineAxis == engineAxis &&
      other.tcpAxis == tcpAxis &&
      other.readbackAxis == readbackAxis &&
      other.detail == detail &&
      other.lastError == lastError &&
      other.degraded == degraded &&
      other.failureKind == failureKind &&
      other.readbackCause == readbackCause &&
      other.retrying == retrying &&
      // Semantic copy: an explicit reason equal to the derived fallback is
      // the same health, and any real wording change still rebuilds the UI.
      other.reason == reason &&
      other.nextStep == nextStep;

  @override
  int get hashCode => Object.hash(
    state,
    engineAxis,
    tcpAxis,
    readbackAxis,
    detail,
    lastError,
    degraded,
    failureKind,
    readbackCause,
    retrying,
    reason,
    nextStep,
  );

  @override
  String toString() =>
      'BridgeHealth(${state.name}, engine: ${engineAxis.name}, '
      'tcp: ${tcpAxis.name}, readback: ${readbackAxis.name}, '
      'reason: $reason, nextStep: $nextStep, lastError: $lastError)';
}

String _axisLabel(AppLocalizations l, BridgeAxisState axis) => switch (axis) {
  BridgeAxisState.unknown => l.healthAxisUnknown,
  BridgeAxisState.up => l.healthLabelNormal,
  BridgeAxisState.degraded => l.healthAxisDegraded,
  BridgeAxisState.down => l.healthLabelNotReady,
  BridgeAxisState.idle => l.healthAxisIdle,
};

/// Whether the built-in detail copy already says the helper is retrying, so
/// [BridgeHealth.detail] must not append [healthRetryingSuffix] again.
bool _detailIncludesRetrying(_HealthDetailKind kind) => switch (kind) {
  _HealthDetailKind.engineStartFailed ||
  _HealthDetailKind.engineRestartFailed ||
  _HealthDetailKind.spawnFailed ||
  _HealthDetailKind.helperExited ||
  _HealthDetailKind.tcpBindFailed => true,
  _ => false,
};

String _localizedDetail(
  AppLocalizations l,
  _HealthDetailKind kind,
  String? arg,
) => switch (kind) {
  _HealthDetailKind.driverMissing => l.healthDetailDriverMissing(
    arg ?? virtualMicDeviceName,
  ),
  _HealthDetailKind.deviceIdFailed => l.healthDetailDeviceIdFailed(
    arg ?? virtualMicDeviceName,
  ),
  _HealthDetailKind.engineStartFailed => l.healthDetailEngineStartFailed,
  _HealthDetailKind.engineRestartFailed => l.healthDetailEngineRestartFailed,
  _HealthDetailKind.engineRecovered => l.healthDetailEngineRecovered,
  _HealthDetailKind.spawnFailed => l.healthDetailSpawnFailed,
  _HealthDetailKind.notBundled => l.healthDetailNotBundled,
  _HealthDetailKind.helperExited => l.healthDetailHelperExited,
  _HealthDetailKind.tcpConnectFailed => l.healthDetailTcpConnectFailed,
  _HealthDetailKind.tcpBindFailed => l.healthDetailTcpBindFailed,
  _HealthDetailKind.monitorIssue => l.healthDetailMonitorIssue,
  _HealthDetailKind.readbackOk => l.healthDetailReadbackOk,
  _HealthDetailKind.monitorInterrupted => l.healthDetailMonitorInterrupted,
  _HealthDetailKind.outputSilent => l.healthDetailOutputSilent,
  _HealthDetailKind.outputReady => l.healthDetailOutputReady,
  _HealthDetailKind.readbackIdle => l.healthDetailReadbackIdle,
  _HealthDetailKind.permission => l.healthMicPermissionDetail,
};

String _localizedReason(AppLocalizations l, _HealthReasonKind kind) =>
    switch (kind) {
      _HealthReasonKind.monitorIssue => l.healthDetailMonitorIssue,
      _HealthReasonKind.monitorInterrupted => l.healthDetailMonitorInterrupted,
      _HealthReasonKind.outputSilent => l.healthDetailOutputSilent,
      _HealthReasonKind.permission => l.healthMicPermissionReason,
      _HealthReasonKind.tcpBindFailed => l.healthReasonTcpBindFailed,
    };

String _localizedNextStep(AppLocalizations l, _HealthNextStepKind kind) =>
    switch (kind) {
      _HealthNextStepKind.waitAutoRetry => l.healthNextStepWaitAutoRetry,
      _HealthNextStepKind.reinstallDriver => l.healthNextStepReinstallDriver,
      _HealthNextStepKind.releasePort => l.healthNextStepReleasePort,
      _HealthNextStepKind.checkMic => l.healthNextStepCheckMic,
      _HealthNextStepKind.waitAutoRecover => l.healthNextStepWaitAutoRecover,
      _HealthNextStepKind.reinstallApp => l.healthNextStepReinstallApp,
      _HealthNextStepKind.logFallback => l.homeBridgeNoticeFallback,
      _HealthNextStepKind.permission => l.healthMicPermissionNextStep,
      _HealthNextStepKind.tcpBindFailed => l.healthNextStepTcpBindFailed,
    };

_HealthReasonKind? _reasonKindForCause(ReadbackCause cause) => switch (cause) {
  ReadbackCause.none => null,
  ReadbackCause.monitorIssue => _HealthReasonKind.monitorInterrupted,
  ReadbackCause.monitorStale => _HealthReasonKind.monitorInterrupted,
  ReadbackCause.outputSilent => _HealthReasonKind.outputSilent,
  ReadbackCause.permission => _HealthReasonKind.permission,
};

_HealthNextStepKind? _nextStepKindForCause(ReadbackCause cause) =>
    switch (cause) {
      ReadbackCause.none => null,
      ReadbackCause.monitorIssue => _HealthNextStepKind.waitAutoRecover,
      ReadbackCause.monitorStale => _HealthNextStepKind.waitAutoRecover,
      ReadbackCause.outputSilent => _HealthNextStepKind.waitAutoRecover,
      ReadbackCause.permission => _HealthNextStepKind.permission,
    };

/// One stderr line → health, or null when the line says nothing about health.
///
/// The returned value carries only the axis that line proves; [nextBridgeHealth]
/// merges it into the process history. Failure patterns are matched first: the
/// helper logs `audio profile=` before it resolves the device, so a missing
/// driver must be able to override that optimistic line.
///
/// Deliberately *not* counted as health: the normal `stop:` shutdown chatter.
/// `engine restart failed` means the output engine is down until the helper
/// reports `engine restart succeeded` (or exits). `monitor start failed` is a
/// degraded *ready* — the output engine is already running, only the readback
/// watchdog lost its tap (often macOS microphone permission) — so it must not
/// send the user to reinstall the driver, and it is not evidence of silence.
BridgeHealth? bridgeHealthFromLogLine(String line) {
  final text = line.trim();
  if (text.isEmpty) return null;

  const deviceNotFound = 'device not found:';
  if (text.startsWith(deviceNotFound)) {
    final target = text.substring(deviceNotFound.length).trim();
    final name = target.isEmpty ? virtualMicDeviceName : target;
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.driverMissing,
      sourceDetailArg: name,
      sourceNextStepKind: _HealthNextStepKind.reinstallDriver,
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.driver,
    );
  }
  if (text.startsWith('setDeviceID failed')) {
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.deviceIdFailed,
      sourceDetailArg: virtualMicDeviceName,
      sourceNextStepKind: _HealthNextStepKind.reinstallDriver,
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.deviceId,
    );
  }
  if (text.startsWith('engine start failed')) {
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.engineStartFailed,
      sourceNextStepKind: _HealthNextStepKind.waitAutoRetry,
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.engineStart,
    );
  }
  if (text.startsWith('[Bridge] engine restart failed')) {
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.engineRestartFailed,
      sourceNextStepKind: _HealthNextStepKind.waitAutoRetry,
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.engineRestart,
    );
  }
  if (text.startsWith('[Bridge] engine restart succeeded')) {
    // Only clears an engine failure in [nextBridgeHealth]; other axes keep
    // whatever the process history proved. `detail` stays diagnostic only.
    return const BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.engineRecovered,
      engineAxis: BridgeAxisState.up,
    );
  }
  if (text.startsWith('[Bridge] start failed')) {
    // Spawning the binary failed (missing execute bit, sandbox denial, …).
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.spawnFailed,
      sourceNextStepKind: _HealthNextStepKind.logFallback,
      lastError: text,
      engineAxis: BridgeAxisState.down,
      tcpAxis: BridgeAxisState.down,
      readbackAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.spawn,
    );
  }
  if (text.startsWith('[Bridge] helper not bundled')) {
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.notBundled,
      sourceNextStepKind: _HealthNextStepKind.reinstallApp,
      lastError: text,
      engineAxis: BridgeAxisState.down,
      tcpAxis: BridgeAxisState.down,
      readbackAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.notBundled,
    );
  }
  if (text.startsWith('[Bridge] helper exited (code')) {
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.helperExited,
      sourceNextStepKind: _HealthNextStepKind.waitAutoRetry,
      lastError: text,
      engineAxis: BridgeAxisState.down,
      tcpAxis: BridgeAxisState.down,
      readbackAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.exit,
    );
  }
  if (text.startsWith('[Bridge] could not connect to')) {
    return BridgeHealth._(
      state: BridgeState.failed,
      sourceDetailKind: _HealthDetailKind.tcpConnectFailed,
      sourceNextStepKind: _HealthNextStepKind.releasePort,
      lastError: text,
      tcpAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.tcpConnect,
    );
  }
  if (text.startsWith('[Bridge] connected to')) {
    return const BridgeHealth._(
      state: BridgeState.ready,
      tcpAxis: BridgeAxisState.up,
    );
  }

  if (text.startsWith('[Bridge] monitor start failed')) {
    return const BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.monitorIssue,
      sourceReasonKind: _HealthReasonKind.monitorIssue,
      sourceNextStepKind: _HealthNextStepKind.checkMic,
      degraded: true,
      readbackAxis: BridgeAxisState.degraded,
      readbackCause: ReadbackCause.monitorIssue,
    );
  }
  if (text.startsWith('[Bridge] monitor listening on')) {
    // The tap is armed, not proven to have delivered a sample. Only a missing
    // TCP line keeps this from being end-to-end ready; `detail` stays
    // diagnostic and is no longer rendered by any surface.
    return const BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.readbackOk,
      readbackAxis: BridgeAxisState.up,
    );
  }
  if (text.startsWith('[Bridge] monitor stopped') ||
      text.startsWith('[Bridge] monitor tap has not delivered')) {
    // The monitor itself is broken: readback is limited, not "no output".
    // Both paths rebuild the monitor immediately, so `monitor listening` is
    // the recovery evidence.
    return const BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.monitorInterrupted,
      sourceReasonKind: _HealthReasonKind.monitorInterrupted,
      sourceNextStepKind: _HealthNextStepKind.waitAutoRecover,
      degraded: true,
      readbackAxis: BridgeAxisState.degraded,
      readbackCause: ReadbackCause.monitorIssue,
    );
  }
  if (text.startsWith('[Bridge] watchdog: monitor tap stale')) {
    // The watchdog's remedy is `requestRestart()`; unlike the rebuild paths
    // above, a successful engine restart does not re-log `monitor listening`
    // (the monitor engine was still running). Keep this cause distinct so
    // `engine restart succeeded` can clear it instead of leaving the UI
    // permanently at 回读检测中断.
    return const BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.monitorInterrupted,
      sourceReasonKind: _HealthReasonKind.monitorInterrupted,
      sourceNextStepKind: _HealthNextStepKind.waitAutoRecover,
      degraded: true,
      readbackAxis: BridgeAxisState.degraded,
      readbackCause: ReadbackCause.monitorStale,
    );
  }
  if (text.startsWith('[Bridge] watchdog: output silent at device')) {
    // The only line that proves the device side stopped producing audio.
    return const BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.outputSilent,
      sourceReasonKind: _HealthReasonKind.outputSilent,
      sourceNextStepKind: _HealthNextStepKind.waitAutoRecover,
      degraded: true,
      readbackAxis: BridgeAxisState.down,
      readbackCause: ReadbackCause.outputSilent,
    );
  }
  if (text.startsWith('pcm2blackhole ready:')) {
    return const BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.outputReady,
      engineAxis: BridgeAxisState.up,
    );
  }
  // The helper writes this before resolving the device and again as
  // `... (live)` on a hot profile switch. The live line says nothing about
  // the engine (a restart may be in progress), so only the startup line
  // counts.
  if (text.startsWith('[Bridge] audio profile=') && !text.contains('(live)')) {
    return const BridgeHealth._(state: BridgeState.ready);
  }
  return null;
}

/// The helper's readback watchdog needs microphone permission. Without it the
/// engine still plays audio, but the detector for a silently dead output is
/// off, so the bridge must stay visible as degraded instead of a bare 正常.
///
/// Retained as the Chinese compat constant for const-context callers; the
/// localized projection lives in the `health*` ARB keys (with identical zh).
const String microphonePermissionDetail =
    '麦克风权限未授予，无声检测已停用，请在系统设置中允许 D3200 Bridge 使用麦克风';

/// Short menu/banner-safe permission cause (15 runes).
const String microphonePermissionReason = '麦克风权限未授予，回读检测受限';

/// Action paired with [microphonePermissionReason].
const String microphonePermissionNextStep = '在系统设置中允许麦克风';

BridgeAxisState _mergeAxis(BridgeAxisState evidence, BridgeAxisState known) =>
    evidence == BridgeAxisState.unknown ? known : evidence;

/// Stateful companion to [bridgeHealthFromLogLine].
///
/// [bridgeHealthFromLogLine] maps one line in isolation; this keeps the facts
/// a single line cannot carry:
///  - app-side `[Bridge] profile=` is written before every spawn, so it is the
///    process boundary: a new helper must re-prove engine, TCP and readback;
///  - a missing driver/setDeviceID/engine-start/TCP failure stays the *reason*
///    when the helper then exits, instead of degrading to the generic exit —
///    the exit only proves it is retrying, not what broke;
///  - the microphone-permission degraded ready survives later `monitor
///    listening`/engine-recovery lines from the same helper process, because
///    the watchdog is still disabled;
///  - readback is sticky per process: `monitor start failed`/watchdog lines
///    stay degraded until `monitor listening` (or, for the watchdog's
///    output-silent and tap-stale verdicts, a successful engine restart)
///    proves recovery.
BridgeHealth nextBridgeHealth(BridgeHealth current, String line) {
  final text = line.trim();
  if (text.isEmpty) return current;

  // App-side spawn boundary; the helper's own startup line is
  // `[Bridge] audio profile=`. Everything the old process proved is gone.
  if (text.startsWith('[Bridge] profile=')) {
    return const BridgeHealth.starting();
  }

  final permission =
      text.startsWith('[Bridge] microphone permission denied;') ||
      text.startsWith('[Bridge] microphone permission still undetermined');
  if (permission) {
    // A dead helper's TCC line is stale; the failure owns the surface.
    if (current.isFailed) return current;
    return BridgeHealth._(
      state: BridgeState.ready,
      sourceDetailKind: _HealthDetailKind.permission,
      sourceReasonKind: _HealthReasonKind.permission,
      sourceNextStepKind: _HealthNextStepKind.permission,
      degraded: true,
      engineAxis: current.engineAxis,
      tcpAxis: current.tcpAxis,
      readbackAxis: BridgeAxisState.degraded,
      readbackCause: ReadbackCause.permission,
    );
  }

  // The monitor only sleeps after the helper already proved a live stream;
  // a sleeping line cannot invent an armed readback. Unknown, degraded, down,
  // permission-restricted, failed and starting states keep their current
  // truth (fail-closed).
  if (text.startsWith('[Bridge] monitor sleeping')) {
    if (current.state == BridgeState.ready &&
        current.engineAxis == BridgeAxisState.up &&
        current.tcpAxis == BridgeAxisState.up &&
        (current.readbackAxis == BridgeAxisState.up ||
            current.readbackAxis == BridgeAxisState.idle) &&
        current.readbackCause == ReadbackCause.none) {
      return BridgeHealth._(
        state: BridgeState.ready,
        sourceDetailKind: _HealthDetailKind.readbackIdle,
        engineAxis: current.engineAxis,
        tcpAxis: current.tcpAxis,
        readbackAxis: BridgeAxisState.idle,
        failureKind: current.failureKind,
      );
    }
    return current;
  }

  final next = bridgeHealthFromLogLine(text);
  if (next == null) return current;

  // A respawned helper re-reports its startup line after a failure. That is
  // a new process: clear the old failure and all old axis evidence.
  if (current.isFailed &&
      text.startsWith('[Bridge] audio profile=') &&
      !text.contains('(live)')) {
    return const BridgeHealth._(state: BridgeState.ready);
  }

  // TCC permission is sticky for the process lifetime. Nothing the same
  // helper says afterwards can re-arm the watchdog; only the app-side spawn
  // boundary above clears it. Later ready lines still prove the engine and
  // TCP axes, so those are merged instead of freezing the old projection.
  if (current.isReady && current.permissionSticky && next.isReady) {
    return BridgeHealth._(
      state: BridgeState.ready,
      detail: current._detailOverride,
      sourceDetailKind: current._detailKind,
      sourceDetailArg: current._detailArg,
      reason: current._reasonOverride,
      sourceReasonKind: current._reasonKind,
      nextStep: current._nextStepOverride,
      sourceNextStepKind: current._nextStepKind,
      retrying: current.retrying,
      degraded: true,
      engineAxis: _mergeAxis(next.engineAxis, current.engineAxis),
      tcpAxis: _mergeAxis(next.tcpAxis, current.tcpAxis),
      readbackAxis: BridgeAxisState.degraded,
      readbackCause: ReadbackCause.permission,
      failureKind: current.failureKind,
    );
  }

  if (next.isFailed) {
    final genericExit = next.failureKind == BridgeFailureKind.exit;
    if (genericExit &&
        current.isFailed &&
        current.failureKind != BridgeFailureKind.none &&
        current.failureKind != BridgeFailureKind.exit) {
      // Keep the actionable cause; the exit only starts the retry ladder.
      final hasCurrentDetail =
          current._detailOverride != null || current._detailKind != null;
      final detailOverride = hasCurrentDetail
          ? current._detailOverride
          : next._detailOverride;
      final detailKind = hasCurrentDetail
          ? current._detailKind
          : next._detailKind;
      final detailArg = hasCurrentDetail
          ? current._detailArg
          : next._detailArg;
      return BridgeHealth._(
        state: BridgeState.failed,
        detail: detailOverride,
        sourceDetailKind: detailKind,
        sourceDetailArg: detailArg,
        reason: current._reasonOverride,
        sourceReasonKind: current._reasonKind,
        nextStep: current._nextStepOverride,
        sourceNextStepKind: current._nextStepKind,
        retrying: true,
        lastError: current.lastError,
        engineAxis: _mergeAxis(next.engineAxis, current.engineAxis),
        tcpAxis: _mergeAxis(next.tcpAxis, current.tcpAxis),
        readbackAxis: _mergeAxis(next.readbackAxis, current.readbackAxis),
        failureKind: current.failureKind,
        readbackCause: current.readbackCause,
      );
    }

    // The retry spawn repeats the same failure line before it exits again;
    // the retrying state is still true and must not flicker off.
    if (current.isFailed &&
        current.retrying &&
        next.lastError == current.lastError) {
      return current;
    }

    return BridgeHealth._(
      state: BridgeState.failed,
      detail: next._detailOverride,
      sourceDetailKind: next._detailKind,
      sourceDetailArg: next._detailArg,
      lastError: next.lastError,
      engineAxis: _mergeAxis(next.engineAxis, current.engineAxis),
      tcpAxis: _mergeAxis(next.tcpAxis, current.tcpAxis),
      readbackAxis: _mergeAxis(next.readbackAxis, current.readbackAxis),
      reason: next._reasonOverride,
      sourceReasonKind: next._reasonKind,
      nextStep: next._nextStepOverride,
      sourceNextStepKind: next._nextStepKind,
      retrying: next.retrying,
      failureKind: next.failureKind,
      readbackCause: next.readbackCause != ReadbackCause.none
          ? next.readbackCause
          : current.readbackCause,
    );
  }

  // Ready evidence from a failed process only revives the specific failure it
  // proves. A driver/TCP/spawn/exit failure must not be cleared by an engine
  // restart or an unrelated monitor line.
  if (current.isFailed) {
    if (text.startsWith('[Bridge] engine restart succeeded') &&
        current.failureKind == BridgeFailureKind.engineRestart) {
      var cause = current.readbackCause;
      var readback = current.readbackAxis;
      if (cause == ReadbackCause.outputSilent ||
          cause == ReadbackCause.monitorStale) {
        // The watchdog that heard silence / went stale is delivering again
        // after the restart it requested.
        readback = BridgeAxisState.up;
        cause = ReadbackCause.none;
      }
      return BridgeHealth._(
        state: BridgeState.ready,
        sourceDetailKind: _HealthDetailKind.engineRecovered,
        engineAxis: BridgeAxisState.up,
        tcpAxis: current.tcpAxis,
        readbackAxis: readback,
        readbackCause: cause,
        sourceReasonKind: _reasonKindForCause(cause),
        sourceNextStepKind: _nextStepKindForCause(cause),
        degraded: cause != ReadbackCause.none,
      );
    }
    if (text.startsWith('[Bridge] connected to') &&
        current.failureKind == BridgeFailureKind.tcpConnect) {
      final cause = current.readbackCause;
      return BridgeHealth._(
        state: BridgeState.ready,
        engineAxis: current.engineAxis,
        tcpAxis: BridgeAxisState.up,
        readbackAxis: current.readbackAxis,
        readbackCause: cause,
        sourceReasonKind: _reasonKindForCause(cause),
        sourceNextStepKind: _nextStepKindForCause(cause),
        degraded: cause != ReadbackCause.none,
      );
    }
    return current;
  }

  var engineAxis = _mergeAxis(next.engineAxis, current.engineAxis);
  var tcpAxis = _mergeAxis(next.tcpAxis, current.tcpAxis);
  var readbackAxis = _mergeAxis(next.readbackAxis, current.readbackAxis);
  var readbackCause = next.readbackCause != ReadbackCause.none
      ? next.readbackCause
      : current.readbackCause;

  if (text.startsWith('[Bridge] monitor listening on')) {
    // A newly armed tap recovers both monitor issues and an output-silent
    // watchdog; the TCC case returned above.
    readbackAxis = BridgeAxisState.up;
    readbackCause = ReadbackCause.none;
  } else if (text.startsWith('[Bridge] engine restart succeeded') &&
      (readbackCause == ReadbackCause.outputSilent ||
          readbackCause == ReadbackCause.monitorStale)) {
    // The watchdog heard silence or lost the tap before requesting a restart;
    // a successful restart is the only recovery line that path produces. A
    // genuine monitor rebuild (`monitor start failed`/`monitor stopped`) stays
    // degraded until a new `monitor listening` proves the tap itself is back.
    readbackAxis = BridgeAxisState.up;
    readbackCause = ReadbackCause.none;
  }

  final nextHasDetail =
      next._detailOverride != null || next._detailKind != null;
  final detailOverride = nextHasDetail
      ? next._detailOverride
      : current._detailOverride;
  final detailKind = nextHasDetail ? next._detailKind : current._detailKind;
  final detailArg = nextHasDetail ? next._detailArg : current._detailArg;
  final nextHasReason =
      next._reasonOverride != null || next._reasonKind != null;
  final reasonOverride = nextHasReason ? next._reasonOverride : null;
  final reasonKind = nextHasReason
      ? next._reasonKind
      : _reasonKindForCause(readbackCause);
  final nextHasNextStep =
      next._nextStepOverride != null || next._nextStepKind != null;
  final nextStepOverride = nextHasNextStep ? next._nextStepOverride : null;
  final nextStepKind = nextHasNextStep
      ? next._nextStepKind
      : _nextStepKindForCause(readbackCause);

  return BridgeHealth._(
    state: BridgeState.ready,
    detail: detailOverride,
    sourceDetailKind: detailKind,
    sourceDetailArg: detailArg,
    engineAxis: engineAxis,
    tcpAxis: tcpAxis,
    readbackAxis: readbackAxis,
    readbackCause: readbackCause,
    // Only an explicit-set reason/nextStep belongs to the line; the merged
    // axes decide the fallback so a pre-merge generic hint cannot stick.
    reason: reasonOverride,
    sourceReasonKind: reasonKind,
    nextStep: nextStepOverride,
    sourceNextStepKind: nextStepKind,
    degraded: readbackCause != ReadbackCause.none,
  );
}
