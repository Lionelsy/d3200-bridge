import 'package:flutter/foundation.dart';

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
    this.detail,
    this.lastError,
    this.degraded = false,
    this.failureKind = BridgeFailureKind.none,
    this.readbackCause = ReadbackCause.none,
    this._reason,
    this._nextStep,
  });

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
  /// unconfirmed axis.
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
       );

  final BridgeState state;

  /// Short Chinese hint; null while starting or for a fully ready bridge.
  ///
  /// Retained for diagnosis/back-compat only — the settings page, Home banner
  /// and menu bar render [reason]/[nextStep].
  final String? detail;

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

  final String? _reason;
  final String? _nextStep;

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

  /// User-facing cause. Non-null whenever the bridge is not end-to-end ready,
  /// including the cold-start [BridgeState.starting] projection. Surfaces
  /// still suppress starting through [needsExplanation]; the public contract
  /// is simply "not ready ⇒ explain", so a caller never has to special-case
  /// the starting state to get a non-null cause.
  String? get reason {
    if (_reason != null) return _reason;
    if (state == BridgeState.starting) return '桥接启动中';
    if (state == BridgeState.failed) return detail;
    if (endToEndReady) return null;
    return _axisReason;
  }

  /// The concrete next action for [reason]; same nullability contract.
  String? get nextStep {
    if (_nextStep != null) return _nextStep;
    if (state == BridgeState.starting) return '等待桥接启动后重试';
    if (state == BridgeState.failed) return '查看桥接日志后重试';
    if (endToEndReady) return null;
    return _axisNextStep;
  }

  /// Short label for the 「桥接状态」 row.
  ///
  /// Only an idle readback gets 「正常（空闲）」; a bare 「正常」 is reserved for
  /// all three axes up. Other partial states keep their cause visible as
  /// 「未就绪」/「正常（受限）」 instead of pretending to be fine.
  String get label {
    switch (state) {
      case BridgeState.starting:
        return '启动中';
      case BridgeState.failed:
        return '异常';
      case BridgeState.ready:
        if (readbackIdle) return '正常（空闲）';
        if (endToEndReady) return '正常';
        if (engineAxis == BridgeAxisState.up &&
            tcpAxis == BridgeAxisState.up &&
            readbackAxis == BridgeAxisState.degraded) {
          return '正常（受限）';
        }
        return '未就绪';
    }
  }

  /// Compact per-axis line for the settings page.
  String get axisSummary =>
      '引擎：${_axisLabel(engineAxis)} · '
      '链路：${_axisLabel(tcpAxis)} · '
      '回读：${_axisLabel(readbackAxis)}';

  String get _axisReason {
    if (engineAxis != BridgeAxisState.up) return '音频引擎未就绪';
    if (tcpAxis != BridgeAxisState.up) return '音频通道尚未接通';
    return '回读检测未就绪';
  }

  String get _axisNextStep {
    if (engineAxis != BridgeAxisState.up) return '等待桥接启动后重试';
    if (tcpAxis != BridgeAxisState.up) return '确认 17890 端口空闲后重试';
    return '检查麦克风权限后重试';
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
    reason,
    nextStep,
  );

  @override
  String toString() =>
      'BridgeHealth(${state.name}, engine: ${engineAxis.name}, '
      'tcp: ${tcpAxis.name}, readback: ${readbackAxis.name}, '
      'reason: $reason, nextStep: $nextStep, lastError: $lastError)';
}

String _axisLabel(BridgeAxisState axis) => switch (axis) {
  BridgeAxisState.unknown => '未确认',
  BridgeAxisState.up => '正常',
  BridgeAxisState.degraded => '受限',
  BridgeAxisState.down => '未就绪',
  BridgeAxisState.idle => '空闲',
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
    final detail = '未找到虚拟声卡 $name，请检查驱动';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '重装驱动后重试',
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.driver,
    );
  }
  if (text.startsWith('setDeviceID failed')) {
    final detail = '无法绑定虚拟声卡 $virtualMicDeviceName，请重装驱动';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '重装驱动后重试',
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.deviceId,
    );
  }
  if (text.startsWith('engine start failed')) {
    const detail = '音频引擎启动失败，正在重试';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '等待桥接自动重试，或查看桥接日志',
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.engineStart,
    );
  }
  if (text.startsWith('[Bridge] engine restart failed')) {
    const detail = '音频引擎重启失败，正在重试';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '等待桥接自动重试，或查看桥接日志',
      lastError: text,
      engineAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.engineRestart,
    );
  }
  if (text.startsWith('[Bridge] engine restart succeeded')) {
    // Only clears an engine failure in [nextBridgeHealth]; other axes keep
    // whatever the process history proved. `detail` stays diagnostic only.
    return const BridgeHealth.ready(
      detail: '音频引擎已恢复',
      engineAxis: BridgeAxisState.up,
    );
  }
  if (text.startsWith('[Bridge] start failed')) {
    // Spawning the binary failed (missing execute bit, sandbox denial, …).
    const detail = '桥接进程启动失败，正在重试';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '查看桥接日志后重试',
      lastError: text,
      engineAxis: BridgeAxisState.down,
      tcpAxis: BridgeAxisState.down,
      readbackAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.spawn,
    );
  }
  if (text.startsWith('[Bridge] helper not bundled')) {
    const detail = '未找到内置桥接程序，请重新安装 App';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '重新安装 App',
      lastError: text,
      engineAxis: BridgeAxisState.down,
      tcpAxis: BridgeAxisState.down,
      readbackAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.notBundled,
    );
  }
  if (text.startsWith('[Bridge] helper exited (code')) {
    const detail = '桥接进程已退出，正在重试';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '等待桥接自动重试，或查看桥接日志',
      lastError: text,
      engineAxis: BridgeAxisState.down,
      tcpAxis: BridgeAxisState.down,
      readbackAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.exit,
    );
  }
  if (text.startsWith('[Bridge] could not connect to')) {
    const detail = '无法连接 App 的音频通道，请检查端口是否被占用';
    return BridgeHealth.failed(
      detail: detail,
      reason: detail,
      nextStep: '释放 17890 端口再试',
      lastError: text,
      tcpAxis: BridgeAxisState.down,
      failureKind: BridgeFailureKind.tcpConnect,
    );
  }
  if (text.startsWith('[Bridge] connected to')) {
    return const BridgeHealth.ready(tcpAxis: BridgeAxisState.up);
  }

  if (text.startsWith('[Bridge] monitor start failed')) {
    return const BridgeHealth.ready(
      detail: '回读检测未就绪，请检查麦克风权限',
      reason: '回读检测未就绪，请检查麦克风权限',
      nextStep: '检查麦克风权限后重试',
      degraded: true,
      readbackAxis: BridgeAxisState.degraded,
      readbackCause: ReadbackCause.monitorIssue,
    );
  }
  if (text.startsWith('[Bridge] monitor listening on')) {
    // The tap is armed, not proven to have delivered a sample. Only a missing
    // TCP line keeps this from being end-to-end ready; `detail` stays
    // diagnostic and is no longer rendered by any surface.
    return const BridgeHealth.ready(
      detail: '回读正常',
      readbackAxis: BridgeAxisState.up,
    );
  }
  if (text.startsWith('[Bridge] monitor stopped') ||
      text.startsWith('[Bridge] monitor tap has not delivered')) {
    // The monitor itself is broken: readback is limited, not "no output".
    // Both paths rebuild the monitor immediately, so `monitor listening` is
    // the recovery evidence.
    return const BridgeHealth.ready(
      detail: '回读检测中断，正在恢复',
      reason: '回读检测中断，正在恢复',
      nextStep: '等待桥接自动恢复，或查看桥接日志',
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
    return const BridgeHealth.ready(
      detail: '回读检测中断，正在恢复',
      reason: '回读检测中断，正在恢复',
      nextStep: '等待桥接自动恢复，或查看桥接日志',
      degraded: true,
      readbackAxis: BridgeAxisState.degraded,
      readbackCause: ReadbackCause.monitorStale,
    );
  }
  if (text.startsWith('[Bridge] watchdog: output silent at device')) {
    // The only line that proves the device side stopped producing audio.
    return const BridgeHealth.ready(
      detail: '未检测到虚拟麦克风输出，正在恢复',
      reason: '未检测到虚拟麦克风输出，正在恢复',
      nextStep: '等待桥接自动恢复，或查看桥接日志',
      degraded: true,
      readbackAxis: BridgeAxisState.down,
      readbackCause: ReadbackCause.outputSilent,
    );
  }
  if (text.startsWith('pcm2blackhole ready:')) {
    return const BridgeHealth.ready(
      detail: '输出设备已就绪',
      engineAxis: BridgeAxisState.up,
    );
  }
  // The helper writes this before resolving the device and again as
  // `... (live)` on a hot profile switch. The live line says nothing about
  // the engine (a restart may be in progress), so only the startup line
  // counts.
  if (text.startsWith('[Bridge] audio profile=') && !text.contains('(live)')) {
    return const BridgeHealth.ready();
  }
  return null;
}

/// The helper's readback watchdog needs microphone permission. Without it the
/// engine still plays audio, but the detector for a silently dead output is
/// off, so the bridge must stay visible as degraded instead of a bare 正常.
const String microphonePermissionDetail =
    '麦克风权限未授予，无声检测已停用，请在系统设置中允许 D3200 Bridge 使用麦克风';

/// Short menu/banner-safe permission cause (15 runes).
const String microphonePermissionReason = '麦克风权限未授予，回读检测受限';

/// Action paired with [microphonePermissionReason].
const String microphonePermissionNextStep = '在系统设置中允许麦克风';

const String _retryingSuffix = '（正在重试）';

String _withRetrySuffix(String text) =>
    text.endsWith(_retryingSuffix) ? text : '$text$_retryingSuffix';

BridgeAxisState _mergeAxis(BridgeAxisState evidence, BridgeAxisState known) =>
    evidence == BridgeAxisState.unknown ? known : evidence;

String? _causeReason(ReadbackCause cause) => switch (cause) {
  ReadbackCause.none => null,
  ReadbackCause.monitorIssue => '回读检测中断，正在恢复',
  ReadbackCause.monitorStale => '回读检测中断，正在恢复',
  ReadbackCause.outputSilent => '未检测到虚拟麦克风输出，正在恢复',
  ReadbackCause.permission => microphonePermissionReason,
};

String? _causeNextStep(ReadbackCause cause) => switch (cause) {
  ReadbackCause.none => null,
  ReadbackCause.monitorIssue => '等待桥接自动恢复，或查看桥接日志',
  ReadbackCause.monitorStale => '等待桥接自动恢复，或查看桥接日志',
  ReadbackCause.outputSilent => '等待桥接自动恢复，或查看桥接日志',
  ReadbackCause.permission => microphonePermissionNextStep,
};

/// Stateful companion to [bridgeHealthFromLogLine].
///
/// [bridgeHealthFromLogLine] maps one line in isolation; this keeps the facts
/// a single line cannot carry:
///  - app-side `[Bridge] profile=` is written before every spawn, so it is the
///    process boundary: a new helper must re-prove engine, TCP and readback;
///  - a missing driver/setDeviceID/engine-start/TCP failure stays the *reason*
///    when the helper then exits, instead of degrading to the generic
///    「桥接进程已退出」 — the exit only proves it is retrying, not what broke;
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
    return BridgeHealth.ready(
      detail: microphonePermissionDetail,
      reason: microphonePermissionReason,
      nextStep: microphonePermissionNextStep,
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
      return BridgeHealth.ready(
        detail: '回读检测空闲休眠',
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
    return const BridgeHealth.ready();
  }

  // TCC permission is sticky for the process lifetime. Nothing the same
  // helper says afterwards can re-arm the watchdog; only the app-side spawn
  // boundary above clears it. Later ready lines still prove the engine and
  // TCP axes, so those are merged instead of freezing the old projection.
  if (current.isReady && current.permissionSticky && next.isReady) {
    return BridgeHealth.ready(
      detail: current.detail,
      reason: current.reason,
      nextStep: current.nextStep,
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
      final detail = _withRetrySuffix(current.detail ?? next.detail!);
      final reason = _withRetrySuffix(current.reason ?? detail);
      return BridgeHealth.failed(
        detail: detail,
        reason: reason,
        nextStep: current.nextStep,
        lastError: current.lastError,
        engineAxis: _mergeAxis(next.engineAxis, current.engineAxis),
        tcpAxis: _mergeAxis(next.tcpAxis, current.tcpAxis),
        readbackAxis: _mergeAxis(next.readbackAxis, current.readbackAxis),
        failureKind: current.failureKind,
        readbackCause: current.readbackCause,
      );
    }

    // The retry spawn repeats the same failure line before it exits again;
    // the 「正在重试」 suffix is still true and must not flicker off.
    if (current.isFailed &&
        (current.detail?.endsWith(_retryingSuffix) ?? false) &&
        next.lastError == current.lastError) {
      return current;
    }

    return BridgeHealth.failed(
      detail: next.detail!,
      lastError: next.lastError,
      engineAxis: _mergeAxis(next.engineAxis, current.engineAxis),
      tcpAxis: _mergeAxis(next.tcpAxis, current.tcpAxis),
      readbackAxis: _mergeAxis(next.readbackAxis, current.readbackAxis),
      reason: next.reason,
      nextStep: next.nextStep,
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
      return BridgeHealth.ready(
        detail: '音频引擎已恢复',
        engineAxis: BridgeAxisState.up,
        tcpAxis: current.tcpAxis,
        readbackAxis: readback,
        readbackCause: cause,
        reason: _causeReason(cause),
        nextStep: _causeNextStep(cause),
        degraded: cause != ReadbackCause.none,
      );
    }
    if (text.startsWith('[Bridge] connected to') &&
        current.failureKind == BridgeFailureKind.tcpConnect) {
      final cause = current.readbackCause;
      return BridgeHealth.ready(
        engineAxis: current.engineAxis,
        tcpAxis: BridgeAxisState.up,
        readbackAxis: current.readbackAxis,
        readbackCause: cause,
        reason: _causeReason(cause),
        nextStep: _causeNextStep(cause),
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

  return BridgeHealth.ready(
    detail: next.detail ?? current.detail,
    engineAxis: engineAxis,
    tcpAxis: tcpAxis,
    readbackAxis: readbackAxis,
    readbackCause: readbackCause,
    // Only an explicitly-set reason/nextStep belongs to the line; the merged
    // axes decide the fallback so a pre-merge generic hint cannot stick.
    reason: next._reason ?? _causeReason(readbackCause),
    nextStep: next._nextStep ?? _causeNextStep(readbackCause),
    degraded: readbackCause != ReadbackCause.none,
  );
}
