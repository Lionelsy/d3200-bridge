import '../l10n/app_l10n.dart';
import '../platform/bridge_health.dart';
import '../protocol/models.dart';
import 'recorder_controller.dart';

/// One scanned device as the native menu sees it.
///
/// Only JSON-native types are exposed; the name is already resolved through
/// [ScannedDevice.displayName] so the native side never re-implements it.
class MenuBarDevice {
  const MenuBarDevice({
    required this.id,
    required this.name,
    required this.rssi,
    required this.boundAdvertised,
  });

  final String id;
  final String name;
  final int rssi;
  final bool boundAdvertised;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'rssi': rssi,
    'boundAdvertised': boundAdvertised,
  };
}

/// Immutable menu-bar view of [RecorderController].
///
/// Every field is derived from the controller's existing public state
/// (`recorder_controller.dart:1209-1244` and its getters). Nothing is cached,
/// nothing is written back, and the native side only reads the derived
/// capabilities instead of guessing them.
class MenuBarSnapshot {
  const MenuBarSnapshot({
    required this.connected,
    required this.bound,
    required this.scanning,
    required this.busy,
    required this.recording,
    required this.paused,
    required this.deviceName,
    required this.micBattery,
    required this.boxBattery,
    required this.micCharging,
    required this.boxCharging,
    required this.audioProfile,
    required this.stateLabel,
    required this.status,
    required this.error,
    required this.devices,
    this.takeStateUnknown = false,
    this.startQueued = false,
    this.takeReadOnly = false,
    this.deviceButtonTake = false,
  });

  final bool connected;
  final bool bound;
  final bool scanning;
  final bool busy;
  final bool recording;
  final bool paused;
  final String? deviceName;
  final int? micBattery;
  final int? boxBattery;
  final bool micCharging;
  final bool boxCharging;
  final String audioProfile;
  final String stateLabel;
  final String? status;
  final String? error;
  final List<MenuBarDevice> devices;

  /// The current device may still hold an App-started take after a BLE drop,
  /// so the next start is fail-closed until a fresh proof clears it.
  ///
  /// Deliberately not serialized: the frozen JSON contract stays at 25 keys.
  final bool takeStateUnknown;

  /// A start is parked behind the previous take's finishing live transport
  /// (`controller.startQueued`): no take exists, only the `0x18/82 01` write
  /// is delayed. Stop therefore means 「取消自动开始」, not 「结束录音」.
  ///
  /// Deliberately not serialized: the frozen JSON contract stays at 25 keys.
  /// Native code derives the queued row from [canStop] instead (see
  /// `MenuBarPopover.isStartQueued`).
  final bool startQueued;

  /// The active take cannot be paused, resumed or stopped from the App: it
  /// was started with the recorder's button or its ownership is unproven.
  ///
  /// Deliberately not serialized: the frozen JSON contract stays at 25 keys.
  final bool takeReadOnly;

  /// The read-only take was started with the recorder's button (selects the
  /// device-button copy over the unconfirmed copy).
  ///
  /// Deliberately not serialized: the frozen JSON contract stays at 25 keys.
  final bool deviceButtonTake;

  // Derived capabilities (spec :97-105).
  //
  // While connected, an unresolved take state is allowed: start probes first
  // and the controller refuses only when the probe cannot confirm. Offline, a
  // bound device with an unknown take must not look startable.
  bool get canStart =>
      !recording &&
      !paused &&
      !busy &&
      !scanning &&
      (connected || (bound && !takeStateUnknown));
  bool get canPause => connected && recording && !busy && !takeReadOnly;
  bool get canResume => connected && paused && !busy && !takeReadOnly;

  /// Also true for a queued start: the stop command then only cancels the
  /// parked `0x18/82 01` (`recorder_controller.dart` `stopRecord`), it never
  /// ends a take. Consumers must not assume a visible take exists behind
  /// `canStop`.
  bool get canStop =>
      connected &&
      (recording || paused || takeStateUnknown || startQueued) &&
      !busy &&
      !(takeReadOnly && (recording || paused));
  bool get canDisconnect =>
      connected && !recording && !paused && !takeStateUnknown && !busy;
  bool get canBind =>
      connected &&
      !bound &&
      !recording &&
      !paused &&
      !takeStateUnknown &&
      !busy;
  bool get canUnbind =>
      connected && bound && !recording && !paused && !takeStateUnknown && !busy;

  /// `takeStateUnknown` is intentionally absent: scan is the only recovery
  /// entry while paused/unknown (the controller refuses a start but must let
  /// the user reconnect and probe/stop). Paused is not an obstacle to scanning
  /// either — the offline paused bar offers 「连接设备」.
  bool get canScan => !connected && !recording && !busy && !scanning;
  bool get canStopScan => scanning;

  /// Keys are frozen by the spec: 25 top-level entries in this order, plus the
  /// four device keys from [MenuBarDevice.toJson]. Values stay JSON-native.
  Map<String, Object?> toJson() => <String, Object?>{
    'connected': connected,
    'bound': bound,
    'scanning': scanning,
    'busy': busy,
    'recording': recording,
    'paused': paused,
    'deviceName': deviceName,
    'micBattery': micBattery,
    'boxBattery': boxBattery,
    'micCharging': micCharging,
    'boxCharging': boxCharging,
    'audioProfile': audioProfile,
    'stateLabel': stateLabel,
    'status': status,
    'error': error,
    'devices': <Map<String, Object?>>[for (final d in devices) d.toJson()],
    'canStart': canStart,
    'canPause': canPause,
    'canResume': canResume,
    'canStop': canStop,
    'canDisconnect': canDisconnect,
    'canBind': canBind,
    'canUnbind': canUnbind,
    'canScan': canScan,
    'canStopScan': canStopScan,
  };

  static MenuBarSnapshot fromController(
    RecorderController controller, {
    AppLocalizations? l10n,
  }) {
    final l = l10n ?? AppL10n.current;
    final scanning = controller.phase == AppPhase.scanning;
    final connecting = controller.phase == AppPhase.connecting;
    // `busy` is a *capability* flag: it mirrors what the controller refuses
    // to interrupt. `blocksNewTake` covers a live transport that cannot even
    // accept a queued start; a transport that is only finishing does not
    // disable 开始录音 (it queues the press), and neither does a finished take
    // that is only converting to WAV. The interruptible auto-transfer still
    // does not disable 开始录音. Connecting is always busy, and a Wi‑Fi export
    // owns the link even while the phase is not `busy`.
    final busy =
        connecting ||
        controller.blocksNewTake ||
        controller.isWifiExportSession ||
        controller.isExporting;
    final recording = controller.recording;
    final paused = controller.recordingPaused;
    final startQueued = controller.startQueued;
    final takeStateUnknown = controller.deviceTakeMayBeOpen;
    final takeReadOnly = controller.activeTakeReadOnly;
    final deviceButtonTake = controller.isDeviceButtonTake;
    // `recordingPaused` already requires `!recording`; keep the invariant
    // explicit so a future change cannot produce a "recording and paused" row.
    assert(!(recording && paused));
    assert(!takeReadOnly || recording || paused);

    // The device whose name/battery the menu may show. While connecting, the
    // target is already `activeDevice`; keep it visible instead of falling back
    // to the previous device's name.
    final displayDevice = controller.connected
        ? controller.activeDevice
        : connecting
        ? (controller.activeDevice ?? controller.lastKnownDevice)
        : controller.lastKnownDevice;
    // Model-level fallback: a fresh `info` whose battery byte was absent keeps
    // `null` (native shows 「读取中…」) instead of mixing old model fields.
    // Strict owner lookup prevents device A's battery from appearing under the
    // name of device B.
    final model = controller.infoForDevice(displayDevice?.id);
    final deviceName = displayDevice?.displayName;
    // Display-only busy wording. `busy` stays the capability flag: a kind is
    // consulted only while busy is true, so the interruptible auto transfer
    // (phase busy but busy false, kind null) can never claim a save. The kind
    // itself is derived from structured controller state, never from raw
    // status/error text, so no exception string becomes a label.
    final busyKind = busy ? controller.busyKind : null;
    final busyLabel = _busyLabel(busyKind, l);
    final state = _stateLabel(
      l: l,
      recording: recording,
      paused: paused,
      startQueued: startQueued,
      takeStateUnknown: takeStateUnknown,
      connecting: connecting,
      scanning: scanning,
      busy: busy,
      connected: controller.connected,
      busyLabel: busyLabel,
    );
    final stateLabel = state.label;
    // Never surface the raw controller status here: during a recording it is
    // «录音中 · 文件 <fileId>», which leaks a device RTC id into the menu bar.
    // The panel instead shows a live elapsed time (local press clock) or a
    // short action hint; stale «已停止录音…» lines are dropped entirely.
    final status = _statusText(
      l: l,
      recording: recording,
      paused: paused,
      takeReadOnly: takeReadOnly,
      deviceButtonTake: deviceButtonTake,
      startQueued: startQueued,
      busy: busy,
      busyLabel: busyLabel,
      busyLabelShown: state.busyLabelShown,
      elapsed: controller.activeTakeElapsed,
    );

    return MenuBarSnapshot(
      connected: controller.connected,
      bound: controller.bound,
      scanning: scanning,
      busy: busy,
      recording: recording,
      paused: paused,
      deviceName: deviceName,
      micBattery: model?.battery,
      boxBattery: model?.boxBattery,
      micCharging: model?.charging ?? false,
      boxCharging: model?.boxCharging ?? false,
      audioProfile: controller.audioProfile.id,
      stateLabel: stateLabel,
      status: status,
      error:
          controller.errorMessage ??
          (controller.wifiHotspotNeedsAttention
              ? (controller.wifiHotspotRestoreUnconfirmed
                    ? l.wifiSheetNetworkAttentionRestore
                    : l.wifiSheetNetworkAttention)
              : _bridgeHint(
                  controller.bridgeHealth,
                  connected: controller.connected,
                  l: l,
                )),
      devices: _candidates(controller),
      takeStateUnknown: takeStateUnknown,
      startQueued: startQueued,
      takeReadOnly: takeReadOnly,
      deviceButtonTake: deviceButtonTake,
    );
  }

  /// Formats bridge trouble for the menu bar's existing `error` row.
  ///
  /// A failed bridge only borrows that row when the controller has nothing
  /// more urgent: a recording/transport error always wins. A ready-but-partial
  /// bridge is surfaced only while the device is connected *and* the engine
  /// axis is proven up — a bare permission line with no engine/TCP evidence
  /// (and every starting state) adds nothing, so a cold start never flashes.
  ///
  /// The wording is composed from the same [BridgeHealth.reason]/[nextStep]
  /// the settings page and Home banner render. Each shape is a single whole
  /// sentence template from the ARB so localized fragments are never
  /// concatenated. The 25-key JSON contract is unchanged: the hint reuses
  /// `error`.
  static String? _bridgeHint(
    BridgeHealth health, {
    required bool connected,
    required AppLocalizations l,
  }) {
    if (health.isFailed) {
      return _bridgeNotice(
        health,
        l: l,
        bare: l.snapshotBridgeError,
        withReason: l.snapshotBridgeErrorReason,
        withStep: l.snapshotBridgeErrorWithStep,
      );
    }
    if (!connected ||
        health.state != BridgeState.ready ||
        health.endToEndReady ||
        health.engineAxis != BridgeAxisState.up) {
      return null;
    }
    return _bridgeNotice(
      health,
      l: l,
      bare: l.notifyBridgeUnhealthyTitle,
      withReason: l.snapshotBridgeNotReadyReason,
      withStep: l.snapshotBridgeNotReadyWithStep,
    );
  }

  static String _bridgeNotice(
    BridgeHealth health, {
    required AppLocalizations l,
    required String bare,
    required String Function(String reason) withReason,
    required String Function(String reason, String nextStep) withStep,
  }) {
    final reason = health.reason;
    if (reason == null) return bare;
    final nextStep = health.nextStep;
    if (nextStep == null) return withReason(reason);
    return withStep(_withoutTrailingSentencePeriod(reason, l), nextStep);
  }

  /// The English with-step templates add `. ` before the next step; built-in
  /// health detail sentences already end with a period, so strip it once to
  /// avoid `..`. The Chinese template uses `；` and keeps the reason verbatim.
  static String _withoutTrailingSentencePeriod(
    String reason,
    AppLocalizations l,
  ) {
    if (l.localeName.startsWith('zh')) return reason;
    return reason.endsWith('.')
        ? reason.substring(0, reason.length - 1)
        : reason;
  }

  /// Busy wording for each display-only [BusyKind].
  ///
  /// `null` is only reachable if the controller reports busy without a kind
  /// (not the case today); it falls back to a neutral label rather than a
  /// wrong one. These labels never gate anything — `busy` and the `can*`
  /// capabilities stay independent.
  static String _busyLabel(BusyKind? kind, AppLocalizations l) {
    switch (kind) {
      case BusyKind.connecting:
        return l.menuStateConnecting;
      case BusyKind.exporting:
        return l.wifiSheetTitleTransferring;
      case BusyKind.downloading:
        return l.snapshotBusyDownloading;
      case BusyKind.deleting:
        return l.snapshotBusyDeleting;
      case BusyKind.syncing:
        return l.snapshotBusySyncing;
      case BusyKind.saving:
        return l.snapshotBusySaving;
      case null:
        return l.snapshotBusyWorking;
    }
  }

  /// Priority: recording > paused > queued start > connecting > scanning >
  /// takeUnknown > connected (busy label while busy) > offline.
  ///
  /// [busyLabelShown] reports structurally whether [label] already carries
  /// [busyLabel] (the connecting state and the connected-but-busy state), so
  /// [_statusText] never compares localized strings.
  static ({String label, bool busyLabelShown}) _stateLabel({
    required AppLocalizations l,
    required bool recording,
    required bool paused,
    required bool startQueued,
    required bool takeStateUnknown,
    required bool connecting,
    required bool scanning,
    required bool busy,
    required bool connected,
    required String busyLabel,
  }) {
    if (recording) return (label: l.statusRecording, busyLabelShown: false);
    if (paused) return (label: l.commonPaused, busyLabelShown: false);
    // The start already queued behind the previous take's save step. This wins
    // over the idle labels so the menu says what will happen next.
    if (startQueued) {
      return (label: l.snapshotStateSavingPrevious, busyLabelShown: false);
    }
    if (connecting) {
      // `busyKind` is `BusyKind.connecting` in this phase, so the busy label
      // and this state label resolve to the same ARB key.
      return (label: l.menuStateConnecting, busyLabelShown: true);
    }
    if (scanning) return (label: l.deviceScanning, busyLabelShown: false);
    if (takeStateUnknown) {
      return (label: l.menuStateTakeUnknown, busyLabelShown: false);
    }
    if (connected && busy) return (label: busyLabel, busyLabelShown: true);
    if (connected) return (label: l.menuStateConnected, busyLabelShown: false);
    return (label: l.menuStateDisconnected, busyLabelShown: false);
  }

  /// One short second line for the menu bar panel.
  ///
  /// The elapsed clock is anchored to the Mac press time, not to the device
  /// `fileId`: after a long session the device RTC can lag by a couple of
  /// seconds, and the panel must answer «how long have I been recording?»
  /// without drifting. A device-button take reads the device-button status; an
  /// unproven read-only take reads the unconfirmed status.
  ///
  /// While busy, the line repeats the operation only when the state line does
  /// not already carry it (offline export keeps 「未连接」 as the state line).
  static String? _statusText({
    required AppLocalizations l,
    required bool recording,
    required bool paused,
    required bool takeReadOnly,
    required bool deviceButtonTake,
    required bool startQueued,
    required bool busy,
    required String busyLabel,
    required bool busyLabelShown,
    required Duration? elapsed,
  }) {
    if (recording) {
      if (takeReadOnly) {
        return deviceButtonTake
            ? l.snapshotStatusDeviceButtonTake
            : l.snapshotStatusTakeUnconfirmed;
      }
      final total = elapsed;
      if (total == null) return l.snapshotStatusReceivingAudio;
      return l.snapshotStatusRecordedElapsed(_formatElapsed(total));
    }
    if (paused) {
      return deviceButtonTake
          ? l.snapshotStatusDeviceButtonTakePaused
          : l.snapshotStatusPausedKept;
    }
    if (startQueued) return l.homeQueuedStartPending;
    if (busy && !busyLabelShown) return busyLabel;
    return null;
  }

  static String _formatElapsed(Duration elapsed) {
    final safe = elapsed.isNegative ? Duration.zero : elapsed;
    final minutes = safe.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = safe.inSeconds.remainder(60).toString().padLeft(2, '0');
    final hours = safe.inHours;
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }

  /// Filter → D3200 first, RSSI descending → de-dupe by id (first wins) →
  /// at most 8. Builds a new list; `controller.devices` is never reordered.
  ///
  /// Only a real advertisement for the persisted bound device is flagged for
  /// the offline `连接 <name>` lookup. No synthetic row is injected: a bound
  /// device that is not advertising yields an empty list, and the native
  /// `connectBoundDevice`/`deviceName` fallback keeps that entry usable.
  static List<MenuBarDevice> _candidates(RecorderController controller) {
    final filtered = controller.devices
        .where((d) => d.looksLikeSoundcore || d.isD3200)
        .toList();
    filtered.sort((a, b) {
      if (a.isD3200 != b.isD3200) return a.isD3200 ? -1 : 1;
      return b.rssi.compareTo(a.rssi);
    });
    final seen = <String>{};
    final out = <MenuBarDevice>[];
    for (final d in filtered) {
      if (!seen.add(d.id)) continue;
      out.add(
        MenuBarDevice(
          id: d.id,
          name: d.displayName,
          rssi: d.rssi,
          boundAdvertised:
              controller.bound && d.id == controller.lastKnownDevice?.id,
        ),
      );
      if (out.length == 8) break;
    }
    return out;
  }
}
