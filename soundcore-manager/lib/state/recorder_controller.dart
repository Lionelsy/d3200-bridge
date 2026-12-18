import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

import '../audio/audio_duration.dart';
import '../audio/audio_profile.dart';
import '../audio/live_level_meter.dart';
import '../audio/ogg_opus.dart';
import '../audio/opus_pcm_decoder.dart';
import '../audio/opus_sample_probe.dart';
import '../audio/opus_wave.dart';
import '../audio/pcm_tap.dart';
import '../ble/ble_error_text.dart';
import '../ble/ble_service.dart';
import '../ble/ble_file_pull.dart';
import '../ble/realtime_stream.dart';
import '../ble/wire_arbiter.dart';
import '../crypto/device_crypto.dart';
import '../platform/app_log.dart';
import '../platform/app_paths.dart';
import '../platform/asr_config.dart';
import '../platform/asr_local_transcription.dart';
import '../platform/asr_service.dart';
import '../platform/asr_transport.dart';
import '../platform/audio_input_service.dart';
import '../platform/background_sync_service.dart';
import '../platform/bridge_health.dart';
import '../platform/bridge_service.dart';
import '../platform/login_item_service.dart';
import '../platform/system_notification.dart';
import '../platform/wifi_network_service.dart';
import '../platform/window_preferences_service.dart';
import '../protocol/commands.dart';
import '../protocol/firmware_compat.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import '../wifi/wifi_auto_join.dart';
import '../wifi/wifi_export_error.dart';
import '../wifi/wifi_export_journal.dart';
import '../wifi/wifi_export_service.dart';
import 'app_settings_store.dart';
import 'device_delete_outcome.dart';
import 'device_delete_policy.dart';
import 'device_delete_status.dart';
import 'device_store.dart';
import 'export_catalog.dart';
import 'latest_write_queue.dart';
import 'local_export_derivatives.dart';
import 'opus_sample_memory.dart';
import 'storage_summary.dart';
import 'transcript_store.dart';
import 'transcript_text.dart';
import 'wav_cleanup.dart';
import 'wav_cleanup_marker_store.dart';
import 'recording.dart';
import 'self_test.dart';
import 'take_identity.dart';
import 'take_identity_store.dart';

export 'recording.dart';
export 'device_delete_outcome.dart';

enum AppPhase { idle, scanning, connecting, ready, busy }

/// Outcome of re-checking a kept or unknown device-delete decision.
enum DeviceDeleteRecheckOutcome { deleted, kept, unavailable }

/// Result of [RecorderController.recheckAndDeleteDeviceCopy].
class DeviceDeleteRecheckResult {
  const DeviceDeleteRecheckResult._(this.outcome, this.reason);

  const DeviceDeleteRecheckResult.deleted()
    : this._(DeviceDeleteRecheckOutcome.deleted, null);

  const DeviceDeleteRecheckResult.kept(DeviceDeleteReason reason)
    : this._(DeviceDeleteRecheckOutcome.kept, reason);

  const DeviceDeleteRecheckResult.unavailable()
    : this._(DeviceDeleteRecheckOutcome.unavailable, null);

  final DeviceDeleteRecheckOutcome outcome;
  final DeviceDeleteReason? reason;
}

/// What the current busy window is actually doing, for menu-bar wording only.
///
/// This is a *display* fact, never a capability: `canStart`/`canStop`, delete,
/// download and export gates must keep using their existing booleans. It can
/// be non-null in a window the menu does not treat as busy (for example a
/// delete lock that has not turned the phase busy yet), so callers must gate
/// on their own busy flag before showing any busy copy (`menu_bar_snapshot.dart`
/// does). The interruptible background auto transfer yields `null`.
enum BusyKind { connecting, exporting, downloading, deleting, syncing, saving }

/// One failed item in a local batch rename. [reason] is user-readable and
/// specific (`同名文件已存在`, `文件名不合法`, ...), never a generic fallback.
class BatchRenameFailure {
  const BatchRenameFailure({
    required this.path,
    required this.label,
    required this.reason,
  });

  /// The original path; failed items are never moved.
  final String path;
  final String label;
  final String reason;
}

/// Raised by [RecorderController.prepareLocalSharePaths] when a selected
/// recording cannot be materialized as a playable file.
///
/// Sharing is all-or-nothing: the caller receives nothing from the failed
/// batch, and every generated sidecar is removed before this is thrown.
class LocalSharePreparationException implements Exception {
  const LocalSharePreparationException(this.failed);

  /// One user-facing line per failed recording (name + reason).
  final List<String> failed;

  @override
  String toString() =>
      'LocalSharePreparationException(${failed.length} failed)';
}

/// Per-item result of [RecorderController.renameLocalExports].
class BatchRenameOutcome {
  const BatchRenameOutcome({
    required this.renamed,
    required this.unchanged,
    required this.failed,
    required this.newPaths,
  });

  final int renamed;

  /// Items whose target name equals their current name (label unchanged).
  final int unchanged;

  final List<BatchRenameFailure> failed;

  /// New paths of the items that were actually renamed, in input order.
  final List<String> newPaths;
}

/// One failed item in [RecorderController.downloadFilesOverBle].
///
/// [reason] is user-readable and specific (`连接中断`, `下载失败`,
/// `录音正在使用`), never a generic fallback.
typedef BatchDownloadFailure = ({int fileId, String reason});

/// Per-item result of [RecorderController.downloadFilesOverBle].
class BatchDownloadOutcome {
  const BatchDownloadOutcome({
    required this.downloaded,
    required this.skipped,
    required this.failed,
    required this.remainingIds,
    required this.cancelled,
  });

  /// Items this call pulled and registered as a local export.
  final int downloaded;

  /// Items that already had a complete local copy when the batch started.
  /// They are not failures and must not appear in [remainingIds].
  final int skipped;

  /// Items that failed, in input order.
  ///
  /// Includes the item at which the batch had to stop before its pull started
  /// (disconnect / live take): that item is the first one the user must retry,
  /// even though it was never attempted. Items after it are only listed in
  /// [remainingIds].
  final List<BatchDownloadFailure> failed;

  /// Items that are not complete yet: failed items plus the ones never
  /// attempted (cancelled, disconnected, live take). Retry only these.
  final List<int> remainingIds;

  /// True when [RecorderController.cancelBleBatchDownload] stopped the batch
  /// during its run; an item already on the wire completes and is counted.
  /// [failed] may still be non-empty: items that failed before the stop are
  /// kept there and in [remainingIds].
  final bool cancelled;
}

/// Which batch operation a [BatchProgress] describes.
enum BatchProgressKind { bleDownload }

/// Lightweight, immutable progress snapshot for the selection toolbar.
///
/// The UI must read the current item index from here instead of guessing from
/// row spinners; [canCancel] says whether a cancel action is meaningful.
class BatchProgress {
  const BatchProgress({
    required this.kind,
    required this.index,
    required this.total,
    required this.label,
    required this.canCancel,
  });

  final BatchProgressKind kind;

  /// 1-based index of the item currently being processed.
  final int index;
  final int total;
  final String label;
  final bool canCancel;
}

/// Immutable byte progress of the BLE pull that currently owns
/// [RecorderController.activeBleDownloadFileId].
///
/// [expected] is 0 until either the device list or the file head supplies a
/// size. The value is replaced (never mutated) on the existing 250 ms
/// notification throttle, so the UI can render bytes and percentage without
/// guessing from [BatchProgress].
class BleDownloadProgress {
  const BleDownloadProgress({
    required this.fileId,
    required this.received,
    required this.expected,
  });

  final int fileId;
  final int received;
  final int expected;

  /// 0…1, or null when the size is not known yet.
  double? get fraction =>
      expected > 0 ? (received / expected).clamp(0.0, 1.0) : null;
}

/// Complete `bound_device.json` payload captured when persistence is
/// requested. Written later, unchanged, by the serial device queue.
typedef _DeviceSnapshot = ({
  bool bound,
  ScannedDevice? device,
  DeviceInfoModel? info,
  String? infoDeviceId,
});

/// One in-flight `.opus → .wav` conversion for one source path.
///
/// [epoch] is the source file id's fresh-open generation when the conversion
/// started and [token] the take that owns the bytes (`null` for offline /
/// catalogue conversions). A caller may share the conversion only when both
/// match; any other caller waits for [settled], which the creator completes
/// after its post-check, quarantine and registration, so it never renames over
/// an output another writer is still publishing.
class _WavConversion {
  _WavConversion(this.future, this.epoch, this.token);

  final Future<String> future;
  final int epoch;
  final int? token;
  final Completer<void> settled = Completer<void>();

  void settle() {
    if (!settled.isCompleted) settled.complete();
  }
}

/// One background catalogue conversion that failed for the exact bytes that
/// were on disk when it failed.
///
/// Keyed by the `.opus` path. A retry is skipped only while both the length
/// and the mtime are unchanged, so a rewritten file is always tried again.
class _FailedWavConversion {
  const _FailedWavConversion({
    required this.fileId,
    required this.length,
    required this.modified,
  });

  final int? fileId;
  final int length;
  final DateTime modified;
}

/// The `just_audio` streams [RecorderController] subscribes to.
///
/// Host tests have no real audio source, so an un-loaded `AudioPlayer` cannot
/// emit deterministic position/duration/state changes. A test can pass
/// `StreamController`s here and drive the controller through the exact
/// listeners [_wirePlayer] installs in production. Every field left null falls
/// back to the matching `AudioPlayer` stream.
class PlaybackStreams {
  const PlaybackStreams({
    this.playerState,
    this.position,
    this.duration,
    this.processingState,
  });

  final Stream<PlayerState>? playerState;
  final Stream<Duration>? position;
  final Stream<Duration?>? duration;
  final Stream<ProcessingState>? processingState;
}

class RecorderController extends ChangeNotifier {
  static const _bleScanTimeout = Duration(seconds: 30);

  /// `EEXIST` errno on macOS/Linux. Only this code from
  /// `File.create(exclusive: true)` means "the target name is taken"; every
  /// other errno is a different filesystem failure.
  static const int _eexistErrno = 17;

  /// Upper bound for `stem`, `stem (1)`, … probing in [saveLocalCopies].
  static const int _maxSaveStemCandidates = 1000;

  /// Upper bound for scratch-name probing (`<target>.tmp`, `<target>.tmp.1`, …).
  static const int _maxTempCandidates = 1000;

  /// Retry ladder for a bound device that is not advertising.
  ///
  /// The last entry repeats, so a device that stays away is not hunted with a
  /// permanent 30 s scan loop: the steady state is a 30 s scan plus a 300 s
  /// wait, i.e. roughly one scan per 5.5 minutes. A user entry point restarts
  /// the ladder at its first step through [resetScanBackoff]; the automatic
  /// timer callback keeps calling [startScan] directly, so the ladder can
  /// never be pinned at 2 s.
  static const _boundReconnectDelays = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 30),
    Duration(seconds: 60),
    Duration(seconds: 120),
    Duration(seconds: 300),
  ];

  RecorderController({
    BleService? ble,
    bool loadPersistedState = true,
    PersistedDeviceLoader? persistedDeviceLoader,
    this.recordingShortcutScanTimeout = const Duration(seconds: 30),
    this.deviceStartProbeTimeout = const Duration(milliseconds: 1200),
    this.startQueueTimeout = const Duration(seconds: 6),
    this.deviceDeletePreStartWait = const Duration(milliseconds: 1500),
    this.deviceDeleteFlushDelay = const Duration(milliseconds: 500),
    this.deviceDeleteRetryDelays = const [
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 6),
      Duration(seconds: 8),
    ],
    this.deviceDeleteAckQuietWindow = const Duration(milliseconds: 300),
    this.fileListQuietWindow = const Duration(milliseconds: 400),
    this.fileListPageTimeout = const Duration(seconds: 8),
    this.fileListRunTimeout = const Duration(seconds: 20),

    /// Upper bound on how long a device-delete recheck waits for an already
    /// running delete flush before failing closed. Injectable for tests.
    this.deviceDeleteRecheckWaitTimeout = const Duration(seconds: 30),
    this.localStorageRefreshMinInterval = const Duration(seconds: 2),
    this.audioProfileSink,
    WifiExportService? wifi,

    /// Test seam: replaces the shared BLE file puller. Production leaves this
    /// null and the controller owns a [BleFilePull] over its own wire.
    @visibleForTesting BleFilePull? blePull,

    /// Test seam: overrides the local clock used for `_AppTake.startedAt`.
    @visibleForTesting DateTime Function()? clock,

    /// Test seam: replaces the take-identity journal. Production owns a
    /// [TakeIdentityStore] under `Support/AnkerRecorder`.
    @visibleForTesting TakeIdentityStore? takeIdentityStore,

    /// Test seam: replaces the `.opus → .wav` converter. Production leaves this
    /// null and uses [OpusWave.convertRawFile]; the host test runner has no
    /// libopus, so a deterministic conversion (and its timing) must be
    /// injectable.
    @visibleForTesting Future<String> Function(String path)? wavConverter,

    /// Test seam: replaces the bounded Opus sample probe that guards device
    /// deletion and derived-WAV cleanup. Production leaves this null and runs
    /// [OpusSampleProbe.check]; the host test runner has no libopus, so a suite
    /// that needs the probe to pass must inject a stub here. The production
    /// default is fail-closed on purpose — see [OpusSampleVerdict.unavailable].
    @visibleForTesting this.opusSampleProbe,

    /// Test seam: replaces the shared ASR service. Production leaves this
    /// null and binds [AsrService.instance]; the default is disabled, so tests
    /// never touch a real service.
    @visibleForTesting AsrService? asrService,

    /// Test seam: replaces the macOS login-item adapter. Tests must never
    /// register a real login item.
    @visibleForTesting LoginItemService? loginItemService,

    /// Test seam: replaces the native window-preference bridge. Tests use a
    /// fake to assert the startup/close values without touching a window.
    @visibleForTesting WindowPreferencesService? windowPreferencesService,

    /// Test seam: replaces the macOS default-input adapter. Tests must never
    /// reach the `soundcore/audioInput` MethodChannel.
    @visibleForTesting AudioInputService? audioInputService,

    /// Test seam: replaces the `just_audio` streams [_wirePlayer] subscribes
    /// to. Production leaves this null and listens to the real [AudioPlayer].
    @visibleForTesting this.playbackStreams,

    /// Test seam: when set, [playExported] awaits this hook after the file
    /// checks and before it touches the player. Host tests have no playable
    /// audio source, so this is the only deterministic way to hold one request
    /// open while a newer one (or a stop) takes over. Production leaves it
    /// null.
    @visibleForTesting this.playbackPrepareGate,

    /// Test seam: replaces the controller's `just_audio` player. Production
    /// leaves this null and constructs its own [AudioPlayer].
    @visibleForTesting AudioPlayer? playbackPlayer,

    /// Test seam: awaited after the export directory scan has finished listing
    /// its entries and before kept paths are merged into the catalog, so a
    /// test can register a path created during the scan. Production leaves
    /// this null.
    @visibleForTesting this.localExportScanHook,
  }) : _ble = ble ?? BleService(),
       _now = clock ?? DateTime.now,
       _player = playbackPlayer ?? AudioPlayer(),
       _takeIdentity =
           takeIdentityStore ?? TakeIdentityStore(enabled: loadPersistedState),
       _wavConverter = wavConverter ?? OpusWave.convertRawFile,
       _asr = asrService ?? AsrService.instance,
       _loginItemService =
           loginItemService ?? const MethodChannelLoginItemService(),
       _windowPreferencesService =
           windowPreferencesService ??
           const MethodChannelWindowPreferencesService(),
       _audioInputService =
           audioInputService ?? MethodChannelAudioInputService(),
       _persistedDeviceLoader = persistedDeviceLoader ?? DeviceStore.load {
    // One serial wire for every BLE write (controller commands and the
    // streaming services alike). The arbiter is strictly FIFO and owns every
    // deadline, so a later `1A/11` can never overtake an earlier `1A/07`, and a
    // stuck streaming write can never block pause/stop forever (2 s
    // interactive deadline). A timeout drops the link; see [_onWireFatal].
    _wire = WireArbiter(
      _ble.writeCommand,
      onFatal: _onWireFatal,
      log: debugPrint,
    );
    _subs.add(
      _ble.scanResults.listen((list) {
        // The peripheral re-advertises several times per second, so the same
        // parsed batch is rebuilt and delivered over and over. Only a real
        // change in the results may notify: otherwise every batch rebuilds the
        // whole app UI and the menu bar snapshot. Auto-connect, the saved-unit
        // promotion and the lastKnown/active refresh still run for every batch.
        final sameResults = _sameScanResults(devices, list);
        devices = list;
        // If we have no saved unit yet, promote a bound D3200 from ads.
        if (lastKnownDevice == null) {
          for (final d in list) {
            if (d.isD3200 || d.looksLikeSoundcore) {
              if (d.isBoundAdvertised || bound) {
                lastKnownDevice = d;
                if (d.isBoundAdvertised) bound = true;
                activeDevice ??= d;
                _scheduleDevicePersist();
                break;
              }
            }
          }
        } else {
          // Refresh MAC/name from ads for the saved id.
          for (final d in list) {
            final saved = lastKnownDevice!;
            if (d.id == saved.id ||
                (d.macAddress != null && d.macAddress == saved.macAddress)) {
              lastKnownDevice = d;
              if (d.isBoundAdvertised) bound = true;
              // A scan advertisement for the previous device must not steal the
              // active slot while another device is being connected.
              if (!connected &&
                  phase != AppPhase.connecting &&
                  !_ble.isConnecting) {
                activeDevice = d;
              }
              break;
            }
          }
        }
        // Bound devices reconnect independently of the scan sheet. Previously
        // auto-connect only lived in that sheet, so a persisted bound device
        // stayed offline until the user opened it manually.
        unawaited(_tryAutoConnectBoundDevice(list));
        if (!sameResults) notifyListeners();
      }),
    );
    _subs.add(
      _ble.connectionState.listen((up) {
        final wasConnected = connected;
        connected = up;
        if (!up) {
          // A device_info from the old link must never be adopted by the next
          // one, even if its stream event is delivered late.
          _acceptDeviceInfo = false;
          // A sync ACK belongs to the link that sent the request; after a drop
          // it is not actionable feedback. A reset is the one exception: the
          // device may reboot right after ACKing, so its pending action stays
          // inside the bounded expected-drop window.
          if (_pendingDeviceAction?.kind != _DeviceActionKind.reset) {
            _pendingDeviceAction = null;
          }
          // Capture this *before* the branch clears `recording`: a drop during
          // a live App take leaves the device-side take boundary unknown. A
          // paused take is not included; it is still tracked by
          // `_currentRecording.paused` across the drop.
          final wasRecording = _appTakeStarted && recording && !recordingPaused;
          if (wasRecording) {
            _deviceTakeMayBeOpenDevices.add(_currentDeviceId);
          }
          // The link is gone: a queued frame must never surface on the next
          // connection. Abandon the queue, and invalidate every live-start /
          // pull transport that was waiting on the old wire so a late start
          // (or its 1A/11) cannot open a session on the new one.
          _wire.failAll(StateError('连接已断开'));
          _liveStartGeneration++;
          _liveStartQueuedFileId = null;
          _liveStartInFlightFileId = null;
          _liveStartInFlightToken = null;
          // A start/resume `01` still on the old link can never complete on the
          // next one; drop its deferred frames. A start write that was already
          // on the wire may have reached the device, so remember the passive
          // drop for the fail-closed stoppable latch.
          _discardStartAckGate(linkDropped: true);
          // A reconnect without an explicit resume must open a new local file
          // (fail closed); a hint from before the drop cannot prove that the
          // same device take continues.
          _resumeHint = null;
          _pullTransportGeneration++;
          // A pull already waiting for slices would otherwise sit on its
          // 90 s inactivity timeout: its wait loop only watches the packet
          // stream. Cancel it now so a batch item (or the single-file pull)
          // reports 连接中断 promptly and the loop stops between items.
          _blePull.cancel();
          final wifiHandoff = isWifiExportSession;
          // Encryption is per-link state. Reset it before the transient
          // `connecting` early return below, otherwise a drop during GATT or
          // handshake would leave the old session/keypair alive.
          if (!wifiHandoff) {
            _resetEncryptSessionForNewLink();
          }
          if (wasRecording &&
              !_explicitDisconnect &&
              !wifiHandoff &&
              !_selfTest.state.value.running) {
            unawaited(
              SystemNotifications.instance.notify(
                AppNotificationKind.recordingDisconnected,
              ),
            );
          }
          // Ignore transient "not ready" while a connect attempt is still running.
          // Emitting false mid-GATT used to force phase=idle and re-enable multi-tap.
          if (phase == AppPhase.connecting || _ble.isConnecting) {
            notifyListeners();
            return;
          }
          phase = wifiHandoff ? AppPhase.busy : AppPhase.idle;
          // Keep lastKnown* + bound + activeDevice for Device-tab offline UI.
          if (info != null) {
            lastKnownInfo = info;
            _lastKnownInfoDeviceId = _infoDeviceId;
          }
          if (activeDevice != null) lastKnownDevice = activeDevice;
          info = null;
          _infoDeviceId = null;

          files = [];
          selectedFileIds.clear();
          selecting = false;
          recording = false;
          _recordWireStatus = 0;
          // A drop before the App asked for stop makes the take boundary
          // unknown; the token may never produce a deletable candidate.
          final droppedTake = _appTake;
          if (droppedTake != null && !droppedTake.appStopRequested) {
            droppedTake.interrupted = true;
            _journalTake(
              token: droppedTake.token,
              owner: TakeOwner.app,
              phase: TakePhase.interrupted,
              fileId: droppedTake.fileId ?? _deviceReportedFileId,
              startedAt: droppedTake.startedAt,
              preStartIds: droppedTake.preStartIds,
              fileIdWasPreExisting: droppedTake.fileIdWasPreExisting,
              identityUnproven: droppedTake.identityUnproven,
            );
          }
          _deviceReportedFileId = null;
          // A drop is a link/take boundary: an inventory still in flight can
          // never supply the next take's duration, and the old binding time
          // must not leak across the reconnect. No cold arm or App-stop wait
          // may survive the link either.
          _clearTransportObservation(advanceEpoch: true);
          _disarmColdKick();
          _clearAppStopWait();
          _lastStoppedFileId = null;
          _lastStoppedPreStartIds = const <int>{};
          _clearAttemptBackgroundSink();
          _takeStatusNamedToken = null;
          _takeStatusNamedFileId = null;
          _stopBatteryPoll();
          // A drop keeps the candidates but must not consume their retry
          // ladder: the armed timers cover a link that is gone. Re-arm on the
          // next `connectionState(true)` after refreshing the inventory.
          _deviceDeleteRetryTimer?.cancel();
          _deviceDeleteRetryTimer = null;
          _deviceDeleteFlushTimer?.cancel();
          _deviceDeleteFlushTimer = null;
          _deviceDeleteRetryAttempts = 0;
          _deviceDeleteDirty = false;
          _cancelPauseClaim();
          _takeLiveEvidenceEpoch = -1;
          _finishFileListRun(_activeFileListRun, _FileListResult.disconnected);
          final deleteWaiter = _deviceDeleteAckWaiter;
          if (deleteWaiter != null && !deleteWaiter.isCompleted) {
            deleteWaiter.complete(_DeleteAck.aborted);
          }
          unawaited(_realtime.stop());
          realtimeState = const RealtimeStreamState();
          _liveStoragePath = null;
          _liveStorageLength = null;
          _resetRealtimeNotifyThrottle();
          // A dropped link ends any self-test and clears the narrow level; the
          // queued start below is the link's, not the next connection's.
          _selfTest.onDisconnected();
          _liveLevelMeter.reset();
          _liveLevelTakeToken = null;
          // `finalizing` mirrors `status == 0 && realtimeState.active`; a drop
          // makes that false, so it must not stay stuck on the newest take.
          _currentRecording?.finalizing = false;
          // A queued start belongs to the link that was finishing the previous
          // take; it must never be sent on the next connection.
          _clearQueuedStart();
          // A shortcut request tied to the link that just dropped must not
          // survive into a later unrelated reconnect.
          final consumesShortcut =
              _recordingShortcutPending &&
              (wasConnected || _recordingShortcutConnectEpoch != null);
          if (consumesShortcut) {
            _finishRecordingShortcut();
            if (!wifiHandoff) {
              statusMessage = '快捷录音未开始';
              errorMessage = '连接已断开，请重新连接后重试';
            }
          }
          unawaited(stopPlayback());
          // Reconnect unexpected drops immediately, except for the expected
          // BLE→Wi-Fi handoff; that reconnect starts after transfer cleanup.
          if (bound && !_explicitDisconnect && !wifiHandoff) {
            _resetBoundReconnectBackoff();
            unawaited(startScan());
          }
        } else {
          _resetBoundReconnectBackoff();
          // Every new link is a new epoch: a sync action captured on the
          // previous link can never be satisfied by a late duplicate ACK.
          _connectionEpoch++;
          // A link restored outside a connect attempt cannot consume a
          // shortcut that was only scanning for its own target.
          if (_recordingShortcutPending &&
              _recordingShortcutConnectEpoch == null &&
              _activeConnectAttemptEpoch == null) {
            _finishRecordingShortcut();
          }
          // A new link is also a transport-report boundary: a list requested on
          // the previous link (or before the reconnect) cannot name this
          // take's file/duration, and a cold arm/App-stop wait from that link
          // must not be reused.
          _clearTransportObservation(advanceEpoch: true);
          _disarmColdKick();
          _clearAppStopWait();
          _clearAttemptBackgroundSink();
          // A journal-restored take has no in-process binding yet. Keep the
          // cold-start gate open (`Duration.zero`) so the first inventory of
          // this link can still prove its file; a live edge re-binds it.
          if (_restoredTake != null) {
            _takeBoundAtElapsed = Duration.zero;
          }
          final pendingAction = _pendingDeviceAction;
          if (pendingAction != null &&
              (pendingAction.kind != _DeviceActionKind.reset ||
                  (pendingAction.deviceId != null &&
                      pendingAction.deviceId != _currentDeviceId))) {
            _pendingDeviceAction = null;
          }
          // A restored/system link has no connect() generation of its own; a
          // normal connect() re-enables acceptance in its success path instead
          // so a stale `true` delivered mid-handshake cannot open the gate.
          if (phase != AppPhase.connecting && !_ble.isConnecting) {
            _acceptDeviceInfo = true;
            _deviceInfoRxBaseline = 0;
          }
          // A live link ends the explicit-disconnect window. BleService emits
          // `false` twice for one logical disconnect (`_cleanupSession` and the
          // `!_fullyReady` follow-up), so clearing this in the `!up` branch made
          // the second `false` scan and auto-reconnect the device the user had
          // just disconnected.
          _explicitDisconnect = false;
          // A new link is a user-visible retry boundary: ids cancelled on the
          // previous link may be auto-transferred again.
          _userCancelledExportIds.clear();
          // A fresh link re-enables queued writes after a previous timeout. The
          // old transport is gone, so nothing of it can overlap the new one.
          _wireBroken = false;
          // Connected (or reconnected) — keep battery fresh while linked.
          // Also drop any stale "未连接"-type error a command fired mid-drop
          // (e.g. a battery poll racing the Wi‑Fi SoftAP handoff) — it no
          // longer reflects reality and would otherwise stick around
          // forever next to a now-online status pill.
          errorMessage = null;
          _startBatteryPoll();
          // A reconnect without a full `connect()` (or a drop that happened
          // before the first flush) must still retry queued auto deletes. The
          // inventory was cleared on disconnect, so fetch it first; the
          // completed list then re-arms the flush with the manifest. A pending
          // finalize-tail claim needs the same manifest refresh, otherwise its
          // background pull can never be scheduled again.
          if (autoDeleteDeviceRecordings &&
              (_pendingDeviceDeletes.isNotEmpty ||
                  _offlineDeleteClaims.isNotEmpty) &&
              !recording &&
              !recordingPaused &&
              _ble.isConnected) {
            _deviceDeleteRetryAttempts = 0;
            unawaited(_requestFileList('deleteReconnect', coalesce: false));
            // Even if that inventory is refused or times out, the reconnect
            // itself is a trigger: a held candidate must not stay parked with
            // an exhausted retry ladder.
            _reschedulePendingDeviceDeletes();
          }
        }
        notifyListeners();
      }),
    );
    _subs.add(_ble.packets.listen(_onPacket));
    _subs.add(
      _ble.logs.listen((m) {
        // Diagnostics only: no widget reads `logs`, and notifying from a
        // 50 Hz-adjacent log stream rebuilt the whole tree for nothing.
        logs = [m, ...logs].take(80).toList();
      }),
    );
    _subs.add(_ble.adapterOn.listen(_onAdapterOn));

    // Controller commands (`0x18/82`, `1B/0E`, `1A/10`, `0x2E/01`, `1A/11`)
    // share [_writeWire]; the streaming services below share the same arbiter
    // through the streaming class. One strict FIFO is what fixes the
    // `1A/07`-overtakes-`1A/11` race, while the arbiter's interactive deadline
    // still guarantees a user's pause/stop cannot wait on a streaming write
    // forever.
    _wifi =
        wifi ??
        WifiExportService(
          blePackets: _ble.packets,
          bleWrite: _writeStreaming,
          crypto: _crypto,
          autoJoiner: const _PlatformWifiAutoJoiner(),
        );
    _realtime = RealtimeBleStream(
      packets: _ble.packets,
      write: _writeStreaming,
      // The guarded seam lets the arbiter tombstone a queued `1A/07` whose
      // session was stopped/superseded while the frame waited. Without it a
      // stop could still be followed by the stale start frame on the wire.
      writeGuarded: _writeStreamingGuarded,
      crypto: _crypto,
      onDecryptedFrame: _onRealtimeOpusFrame,
    );
    unawaited(_pcmTap.start());
    _blePull =
        blePull ??
        BleFilePull(
          packets: _ble.packets,
          write: _writeStreaming,
          // The pull's only write is its `1A/07`; the guarded seam lets the
          // arbiter tombstone a queued request whose pull was cancelled/
          // superseded instead of writing it after a live `1A/11`.
          writeGuarded: _writeStreamingGuarded,
          crypto: _crypto,
        );
    _subs.add(_wifi.progress.listen(_onWifiProgress));
    _subs.add(_realtime.stateStream.listen(_onRealtimeState));
    // Live-transcription events come from the ASR service, not the BLE link;
    // a flood there can never starve the BLE event loop (坑 9).
    _subs.add(_asr.events.listen(_handleAsrEvent));
    _asr.health.addListener(_onAsrHealthChanged);
    _wirePlayer();
    final loadIdentity = loadPersistedState || takeIdentityStore != null;
    _settingsReady = !loadIdentity;
    _preferencesReady = !loadPersistedState;
    _settingsLoaded = loadIdentity
        ? Future.wait<void>([
            if (loadPersistedState) _loadPersistedSettings(),
            _loadTakeIdentity(),
          ]).whenComplete(() => _settingsReady = true)
        : Future<void>.value();
    if (loadPersistedState) {
      unawaited(_settingsLoaded);
      unawaited(_loadLocalExports());
      _transcriptsLoaded = _loadPersistedTranscripts();
    }
    if (loadPersistedState || persistedDeviceLoader != null) {
      _persistedDeviceLoaded = _loadPersistedDevice();
      unawaited(_persistedDeviceLoaded);
    } else {
      _persistedDeviceLoaded = Future<void>.value();
    }
  }

  Future<void> _loadTakeIdentity() async {
    if (!_takeIdentity.enabled) return;
    await _takeIdentity.load();
    if (_takeIdentity.loadFailed) {
      stderr.writeln(
        '[MicMode] take identity journal failed to load; resume/delete '
        'disabled for this run',
      );
      return;
    }
    final restored = _takeIdentity.latestResumableAppTake();
    if (restored == null) return;
    _restoredTake = restored;
    // The restored identity already exists in the journal; a cold-start
    // inventory may supply its duration. `Duration.zero` keeps the
    // binding-time gate from rejecting every run before the first live edge.
    _takeBoundAtElapsed ??= Duration.zero;
    // Do not clear a token this process already minted (it cannot happen on
    // the startup path, but a test seam may inject a loaded store late).
    _takeToken ??= restored.token;
    if (restored.token > _lastTakeToken) _lastTakeToken = restored.token;
    stderr.writeln(
      '[MicMode] restored take ${restored.token} file=${restored.fileId} '
      'phase=${restored.phase.name} device=${restored.deviceSerial ?? "-"}',
    );
  }

  Future<void> _loadPersistedSettings() async {
    AppSettings s;
    try {
      s = await AppSettingsStore.load();
    } catch (error) {
      // A settings read must never abort startup. Automatic device deletion is
      // destructive, so an unreadable file fails closed for that one flag
      // while the rest keep their documented defaults.
      debugPrint('[Settings] load failed, auto-delete disabled: $error');
      s = const AppSettings(autoDeleteDeviceRecordings: false);
    }
    autoRealtime = s.autoRealtime;
    audioProfile = AudioProfile.parse(s.audioProfile);
    unawaited(_applyAudioProfile());
    autoDeleteDeviceRecordings = s.autoDeleteDeviceRecordings;
    autoGenerateWav = s.autoGenerateWav;
    _silentStart = s.silentStart;
    _hideOnClose = s.hideOnClose;
    _audioInputService.seedAutoRestoreDefaultInput(s.autoRestoreDefaultInput);
    _wifi.autoJoinHotspot = s.autoJoinSoftAp;
    // 实时转写开关在自己的文件里（R1b 冻结 AppSettings 字段）；持久化为
    // 开时先探测已配置的 ASR 服务，未配置/不可达即回落关闭（fail-closed：
    // 服务问题绝不影响录音主流程）。
    unawaited(_loadAsrEnabled());
    // Adopt the disclosure flag before the legacy pending-delete write below:
    // that save snapshots every field, and `_persistSettings` may await
    // `_settingsLoaded` (this method) unless the loaded gate is already open.
    _autoDeleteNoticeSeen = s.autoDeleteNoticeSeen;
    _autoDeleteNoticeSeenLoaded = true;
    // I7: ids persisted by a previous process have no in-memory App-take facts,
    // so they can never be re-verified. Never carry them into this run; the
    // empty list is written back below.
    final hadLegacyPendingDeletes = s.pendingDeviceDeletes.isNotEmpty;
    _pendingDeviceDeletes.clear();
    if (hadLegacyPendingDeletes) await _persistSettings();
    _preferencesReady = true;
    notifyListeners();
    // Dart is the user-intent source, but native had to decide visibility
    // before this load. Repair the native cache and ask it to show the main
    // window only when silentStart is off; never hide here (that would flash).
    unawaited(_applyWindowPreferences(initial: true));
    if (connected) unawaited(_flushPendingDeviceDeletes());
    unawaited(_refreshPendingWifiExport());
  }

  Future<void> _persistSettings({bool strict = false}) async {
    // A save can race the asynchronous load (menu-bar profile changes land
    // before `_loadPersistedSettings` resumes). Waiting keeps the still-unread
    // notice flag from being stamped into the file as "seen". Once the load
    // has adopted the persisted value this gate is open, so the legacy
    // pending-delete write inside `_loadPersistedSettings` cannot self-wait.
    if (!_autoDeleteNoticeSeenLoaded) await _settingsLoaded;
    final autoRealtimeValue = autoRealtime;
    final audioProfileId = audioProfile.id;
    final autoDeleteValue = autoDeleteDeviceRecordings;
    final noticeSeen = _autoDeleteNoticeSeen;
    final pendingDeletes = _pendingDeviceDeletes.keys.toList()..sort();
    final silentStartValue = _silentStart;
    final hideOnCloseValue = _hideOnClose;
    final autoGenerateWavValue = autoGenerateWav;
    await AppSettingsStore.update(
      (current) => current.copyWith(
        autoRealtime: autoRealtimeValue,
        audioProfile: audioProfileId,
        autoDeleteDeviceRecordings: autoDeleteValue,
        autoDeleteNoticeSeen: noticeSeen,
        pendingDeviceDeletes: pendingDeletes,
        silentStart: silentStartValue,
        hideOnClose: hideOnCloseValue,
        autoGenerateWav: autoGenerateWavValue,
      ),
      strict: strict,
    );
  }

  _RecordingSession? get _currentRecording =>
      _recordingSessions[_currentSessionId];
  bool get _liveProcessing =>
      recording ||
      // A paused take is still open on the device: it must keep the local
      // export/delete/transfer entry points closed until it is stopped.
      recordingPaused ||
      realtimeState.active ||
      (_currentRecording?.finalizing ?? false);

  /// D24: local delete/rename must fail closed while any transfer owns the
  /// catalog or a local file. The UI's `busy` is not a security boundary;
  /// every controller entry point checks this itself.
  String? get _localMutationBlockedReason {
    final transfer = _transferMutationBlockedReason;
    if (transfer != null) return transfer;
    if (_wavCleanupRunning) return '正在清理 WAV，请稍后重试';
    return null;
  }

  /// Transfer half of [_localMutationBlockedReason], shared with WAV cleanup's
  /// own re-checks (which run *while* `_wavCleanupRunning` is true and must not
  /// block themselves).
  String? get _transferMutationBlockedReason {
    if (isExporting ||
        isWifiExportSession ||
        autoTransferActive ||
        _bleBatchDownloadRunning ||
        activeBleDownloadFileId != null) {
      return '当前有导出/下载任务，请稍后重试';
    }
    return null;
  }

  /// A paused take that is not bound to a device file yet.
  ///
  /// The device can list the still-open take before `1A06`/`1A08` provides its
  /// id, and the per-id lock cannot match that row to the take. Deleting any
  /// row in this state could delete the paused recording, so every device
  /// delete stays refused until the take is bound.
  bool get _hasUnboundPausedTake {
    final session = _currentRecording;
    return recordingPaused &&
        session != null &&
        session.fileId == null &&
        session.path == null;
  }

  RecordingReference? get currentRecordingReference {
    final session = _currentRecording;
    if (session == null) return null;
    return RecordingReference(
      sessionId: session.id,
      fileId: session.fileId,
      path: session.path,
    );
  }

  /// Whether [ref] may be the device take whose state is currently unknown.
  ///
  /// Scope the global [deviceTakeMayBeOpen] fail-closed state to the current
  /// recording reference so unrelated history rows/details keep working:
  /// session id wins, then path, then file id. With no current reference or
  /// no comparable identity, return false (unrelated).
  bool deviceTakeMayBeOpenFor(RecordingReference ref) {
    if (!deviceTakeMayBeOpen) return false;
    final current = currentRecordingReference;
    if (current == null) return false;
    if (ref.sessionId != null) {
      return current.sessionId != null &&
          ref.sessionId == current.sessionId;
    }
    if (ref.path != null && current.path != null) {
      return ref.path == current.path;
    }
    if (ref.fileId != null && current.fileId != null) {
      return ref.fileId == current.fileId;
    }
    return false;
  }

  String _recordingKey({int? fileId, String? path}) {
    final id = fileId ?? (path == null ? null : fileIdFromPath(path));
    return id == null ? 'path:$path' : 'file:$id';
  }

  _RecordingSession? _sessionForReference(RecordingReference ref) {
    if (ref.sessionId != null) return _recordingSessions[ref.sessionId];
    final id =
        ref.fileId ?? (ref.path == null ? null : fileIdFromPath(ref.path!));
    for (final session in _recordingSessions.values.toList().reversed) {
      if (id != null && session.fileId == id ||
          ref.path != null && session.path == ref.path) {
        return session;
      }
    }
    return null;
  }

  RecordingViewData recordingView(RecordingReference ref) {
    final session = _sessionForReference(ref);
    final id =
        session?.fileId ??
        ref.fileId ??
        (ref.path == null ? null : fileIdFromPath(ref.path!));
    // [localPathsByFileId] is the authoritative fileId → local path index.
    // It is rebuilt together with [exportedPaths] by [_registerExportedPaths]
    // through [ExportCatalog.fileIdFromPath] — the same parser [fileIdFromPath]
    // delegates to — and [ExportCatalog.newestPathsFirst] keeps one path per
    // id. A miss therefore proves there is no local copy; never scan
    // [exportedPaths] here: that O(E) fallback ran on the device tab's
    // per-row hot path and could never assign.
    var path = id == null ? null : localPathsByFileId[id];
    path ??= session?.path ?? ref.path;
    final key = _recordingKey(fileId: id, path: path);
    final metadata = _transcriptMetadata[key];
    final stored = path == null
        ? (id == null ? null : transcriptForFileId(id))
        : transcriptForPath(path);
    final current = session != null && session.id == _currentSessionId;
    final currentToken = _appTake?.token ?? _takeToken;
    final storedToken = id == null ? null : _asrFinalTokenByFileId[id];
    // Live partial 的唯一渲染挂点：视图属于当前会话、且 partial 的
    // takeToken 与当前 take 一致时展示。partial 不要求本条还没有落库文本：
    // 同一 fileId 的新 take 必须盖住旧 take 的 stored（坑 34）。partial
    // 绝不写 [statusMessage] —— home subtitle 与菜单栏消费该字段，写进去
    // 会把草稿泄入 25-key 快照。
    final liveForCurrent =
        current &&
        _livePartialText.isNotEmpty &&
        _livePartialTakeToken != null &&
        _livePartialTakeToken == currentToken;
    // 旧 take 落库的 stored 只在没有 live 草稿、且它确实属于当前 take 时
    // 显示。token 匹配是唯一证据：当前 take 仍在进行（currentToken 非空）
    // 而 stored 记的是另一个 token，说明 fileId 被新 take 复用，旧文本不得
    // 冒充本段转写。stored 没有 token 归属（历史/设备转写、跨进程恢复的
    // 暂停续录）时不做推断，照旧展示。
    final staleStored =
        current &&
        !liveForCurrent &&
        currentToken != null &&
        storedToken != null &&
        storedToken != currentToken;
    final text = liveForCurrent
        ? _livePartialText
        : staleStored
        ? ''
        : stored ?? '';
    final savedTranslation = _recordingTranslations[key];
    final translated = savedTranslation?.sourceRevision == metadata?.revision
        ? savedTranslation
        : null;
    // A cleaned WAV's label survives on the canonical `<id>.opus`. Only the
    // canonical path uses it: a user rename after cleanup must win, and a
    // still-present WAV already carries its own label.
    String? cleanupLabel;
    if (id != null && path != null && p.basename(path) == '$id.opus') {
      cleanupLabel = _wavCleanupLabels[id];
    }
    final label =
        cleanupLabel ??
        (path == null ? '' : ExportCatalog.editableLabelFromPath(path));
    final title = label.isNotEmpty
        ? label
        : id == null
        ? '当前录音'
        : _recordingDateTitle(id);
    return RecordingViewData(
      reference: RecordingReference(
        sessionId: ref.sessionId,
        fileId: id,
        path: path,
      ),
      path: path,
      title: title,
      text: text,
      translation: translated,
      sourceLanguage: metadata?.sourceLanguage,
      live: current && recording,
      paused: session?.paused ?? false,
      audioLocked:
          (current && (recording || session.paused || session.finalizing)) ||
          _isRecordingAudioLocked(id, path),
      finalizing:
          (session?.finalizing ?? false) || _finalizingRecordings.contains(key),
    );
  }

  String _recordingDateTitle(int id) {
    final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
    String pad(int value) => value.toString().padLeft(2, '0');
    return '${date.year}/${pad(date.month)}/${pad(date.day)} ${pad(date.hour)}:${pad(date.minute)}';
  }

  /// Whether the local/device file behind [id]/[path] is still owned by an
  /// active take. A paused take counts as active: the device still holds it
  /// open, so delete/download/export/playback must stay refused. A dropped
  /// App take counts too: until a probe/stop confirms the device state, its
  /// local mirror is the only copy and must stay locked like a paused take.
  bool _isRecordingAudioLocked(int? id, String? path) {
    final current = _currentRecording;
    final matches =
        current != null &&
        ((id != null && current.fileId == id) ||
            (path != null && current.path == path));
    final unknownTake = deviceTakeMayBeOpen && matches;
    return matches &&
            (recording ||
                recordingPaused ||
                realtimeState.active ||
                current.finalizing ||
                unknownTake) ||
        (id != null && recording && realtimeState.fileId == id) ||
        _finalizingRecordings.contains(_recordingKey(fileId: id, path: path));
  }

  void _requireFinishedRecording(String path) {
    if (_isRecordingAudioLocked(fileIdFromPath(path), path)) {
      throw StateError('录音保存后再试');
    }
  }

  bool get fileProcessingBusy => _liveProcessing;

  void _bindCurrentRecording({int? fileId, String? path}) {
    final session = _currentRecording;
    if (session == null) return;
    final take = _appTake;
    // A stale resumed pre-start file can become live before this start's own
    // file (the device left the previous take open). Never let it claim the
    // new session; the announced App file will bind when its stream starts.
    if (session.fileId == null) {
      if (fileId != null && take != null && !_isBoundTakeFile(take, fileId)) {
        return;
      }
      session.fileId = fileId ?? (path == null ? null : fileIdFromPath(path));
    } else if (fileId != null && fileId != session.fileId) {
      // A previous take can finish asynchronously after the next one starts.
      // The one exception is a session that was bound to a background file
      // before the real App file became live: retarget it exactly once.
      final retarget =
          take != null &&
          !_isBoundTakeFile(take, session.fileId!) &&
          _isBoundTakeFile(take, fileId);
      if (!retarget) return;
      session.fileId = fileId;
    }
    if (path != null) session.path = path;
  }

  Future<void> _loadPersistedDevice() async {
    final saved = await _persistedDeviceLoader();
    if (saved.device == null && !saved.bound) return;
    lastKnownDevice = saved.device;
    lastKnownInfo = saved.info;
    // DeviceStore only returns info whose infoDeviceId matched the saved
    // device; the owner keeps the strict `infoForDevice` lookup honest.
    _lastKnownInfoDeviceId = saved.info == null ? null : saved.device?.id;
    if (saved.bound) bound = true;
    // Surface on Device tab even before this session connects.
    activeDevice ??= lastKnownDevice;
    notifyListeners();
    if (saved.bound && saved.device != null) {
      unawaited(_startBoundDeviceReconnect());
    }
  }

  Future<void> _startBoundDeviceReconnect() async {
    if (connected ||
        phase == AppPhase.scanning ||
        phase == AppPhase.connecting ||
        _ble.isConnecting) {
      return;
    }
    statusMessage = '正在自动连接已绑定设备…';
    await startScan();
  }

  /// Start a take from the menu bar (or the headless test hook).
  ///
  /// The historical name comes from the removed iOS Action Button consumer;
  /// no keyboard shortcut is bound to this method anywhere in the app. The
  /// menu bar "开始录音" row and `SOUNDCORE_AUTORECORD=1` are the only callers.
  ///
  /// Repeated invocations coalesce while a request is pending or sending. A
  /// request belongs to one request generation, one connect attempt and its
  /// target device, and is never retained beyond that attempt: a drop, an
  /// explicit teardown, cancellation, timeout, failure or a newer attempt
  /// clears it, so a later unrelated connection never starts a recording.
  Future<void> requestRecordingFromShortcut() async {
    shortcutNavigationRevision++;
    notifyListeners();

    if (_recordingShortcutPending || _recordingShortcutStarting) return;
    if (recording) {
      statusMessage = '录音中';
      errorMessage = null;
      notifyListeners();
      return;
    }
    // A paused take is still open on the device: starting another one would
    // create a second take. Point the user at resume/stop instead.
    if (recordingPaused) {
      _failRecordingShortcut('录音已暂停，请继续或结束当前录音');
      return;
    }
    if (_wifiExportBlocksRecording) {
      _failRecordingShortcut('正在导出录音，暂时无法开始新的录音');
      return;
    }

    _recordingShortcutPending = true;
    final requestEpoch = ++_recordingShortcutEpoch;
    _recordingShortcutConnecting = false;
    _recordingShortcutConnectEpoch = null;
    _recordingShortcutConnectDeviceId = null;
    _recordingShortcutConnectDeviceMac = null;
    _recordingShortcutTargetId = null;
    _recordingShortcutTargetMac = null;
    _recordingShortcutTargetKnown = false;
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = null;
    // Capture the target synchronously, before the first await: the persisted
    // load may suspend and another device may be promoted into activeDevice
    // meanwhile. lastKnownDevice is preferred, activeDevice is enough.
    _captureRecordingShortcutTarget(lastKnownDevice ?? activeDevice);
    statusMessage = connected ? '正在开始快捷录音…' : '快捷录音：正在准备连接…';
    errorMessage = null;
    notifyListeners();

    await _persistedDeviceLoaded;
    if (!_isRecordingShortcutCurrent(requestEpoch)) return;

    if (recording) {
      _finishRecordingShortcut();
      statusMessage = '录音中';
      notifyListeners();
      return;
    }

    // The persisted load may have been suspended while a connect claimed the
    // still-unknown target. Resolve it now and drop the request if the saved
    // recorder is not the device that attempt is connecting.
    if (!_recordingShortcutTargetKnown) {
      _captureRecordingShortcutTarget(lastKnownDevice ?? activeDevice);
    }
    if (_recordingShortcutConnectEpoch != null &&
        !_shortcutTargetMatchesClaimedDevice()) {
      _failRecordingShortcut('快捷录音目标已变更，请重新连接后重试');
      return;
    }

    if (connected && _ble.isConnected) {
      if (blocksRecordingControl) {
        _failRecordingShortcut('设备正忙，请稍后再按一次操作按钮');
        return;
      }
      await _runPendingRecordingShortcutIfReady();
      return;
    }

    if (!bound || lastKnownDevice == null) {
      _failRecordingShortcut('未找到已绑定的录音豆，请先在应用中连接设备');
      return;
    }

    statusMessage = '快捷录音：正在连接 ${lastKnownDevice!.displayName}…';
    _startRecordingShortcutScanTimeout(requestEpoch);
    if (phase == AppPhase.connecting || _ble.isConnecting) {
      final activeAttemptEpoch = _activeConnectAttemptEpoch;
      if (activeAttemptEpoch == null) {
        // `connecting`/`isConnecting` without an owned connect attempt is a
        // stale link (for example forceDisconnect's awaits, or a BLE connect
        // still unwinding after that teardown invalidated it). Binding to
        // `_connectAttemptEpoch` here would attach the request to an epoch no
        // `connect()` finally can release, and cancelling the timeout while
        // skipping the scan would leave it pending forever. Fail cleanly so a
        // later press starts a fresh attempt.
        _failRecordingShortcut('连接正在结束，请稍后重试');
        return;
      }
      _recordingShortcutConnecting = true;
      if (_recordingShortcutConnectEpoch == null) {
        _recordingShortcutConnectEpoch = activeAttemptEpoch;
        _recordingShortcutConnectDeviceId = activeDevice?.id;
        _recordingShortcutConnectDeviceMac = activeDevice?.macAddress;
        if (_recordingShortcutTargetKnown &&
            !_shortcutTargetMatchesClaimedDevice()) {
          _failRecordingShortcut('快捷录音目标已变更，请重新连接后重试');
          return;
        }
      }
      _recordingShortcutTimer?.cancel();
      _recordingShortcutTimer = null;
    }
    notifyListeners();

    if (phase != AppPhase.scanning &&
        phase != AppPhase.connecting &&
        !_ble.isConnecting) {
      // The menu/action-button request is an explicit attempt: start the
      // reconnect ladder over instead of inheriting up to a 5 min wait.
      resetScanBackoff();
      await startScan();
      if (_isRecordingShortcutCurrent(requestEpoch) &&
          !connected &&
          phase == AppPhase.idle &&
          errorMessage != null) {
        _failRecordingShortcut(errorMessage!);
      }
    }
  }

  /// Record the target recorder identity captured for the pending shortcut
  /// request. An unknown target (neither id nor MAC yet) stays unknown so a
  /// concurrent connect may claim the request until persisted state resolves.
  void _captureRecordingShortcutTarget(ScannedDevice? target) {
    if (target == null) return;
    final id = target.id.isEmpty ? null : target.id;
    final mac = target.macAddress;
    if (id == null && mac == null) return;
    _recordingShortcutTargetId = id;
    _recordingShortcutTargetMac = mac;
    _recordingShortcutTargetKnown = true;
  }

  bool _deviceMatchesRecordingShortcutTarget(ScannedDevice d) {
    if (!_recordingShortcutTargetKnown) return true;
    final targetId = _recordingShortcutTargetId;
    final targetMac = _recordingShortcutTargetMac;
    if (targetId != null && d.id == targetId) return true;
    if (targetMac != null &&
        d.macAddress != null &&
        d.macAddress == targetMac) {
      return true;
    }
    return false;
  }

  /// Whether a resolved target identity still matches the device the bound
  /// connect attempt claimed. Missing claim identity cannot prove a mismatch.
  bool _shortcutTargetMatchesClaimedDevice() {
    if (!_recordingShortcutTargetKnown) return true;
    final claimedId = _recordingShortcutConnectDeviceId;
    final claimedMac = _recordingShortcutConnectDeviceMac;
    if (claimedId == null && claimedMac == null) return true;
    final targetId = _recordingShortcutTargetId;
    final targetMac = _recordingShortcutTargetMac;
    if (claimedId != null && targetId != null && claimedId == targetId) {
      return true;
    }
    if (claimedMac != null && targetMac != null && claimedMac == targetMac) {
      return true;
    }
    return false;
  }

  /// Bind a pending shortcut request to the connect attempt that just started.
  /// A request already owned by another attempt, or whose known target is a
  /// different recorder, is discarded instead of riding along.
  void _claimRecordingShortcutForConnect(
    int attemptEpoch,
    ScannedDevice device,
  ) {
    if (!_recordingShortcutPending) return;
    final boundEpoch = _recordingShortcutConnectEpoch;
    if (boundEpoch != null && boundEpoch != attemptEpoch) {
      _finishRecordingShortcut();
      return;
    }
    if (_recordingShortcutTargetKnown &&
        !_deviceMatchesRecordingShortcutTarget(device)) {
      _finishRecordingShortcut();
      return;
    }
    _recordingShortcutConnecting = true;
    _recordingShortcutConnectEpoch = attemptEpoch;
    _recordingShortcutConnectDeviceId = device.id;
    _recordingShortcutConnectDeviceMac = device.macAddress;
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = null;
  }

  /// Called when a connect attempt leaves its async chain. The attempt stops
  /// owning the request; if it still owns the controller state and a dead link
  /// ended the attempt, the pending shortcut fails once with disconnect copy.
  void _releaseRecordingShortcutForConnect(int attemptEpoch) {
    final stillActive = _activeConnectAttemptEpoch == attemptEpoch;
    if (stillActive) _activeConnectAttemptEpoch = null;
    final boundToAttempt =
        _recordingShortcutPending &&
        _recordingShortcutConnectEpoch == attemptEpoch;
    if (boundToAttempt) {
      _finishRecordingShortcut();
    }
    if (!stillActive ||
        _disposed ||
        _explicitDisconnect ||
        attemptEpoch != _connectAttemptEpoch) {
      return;
    }
    final deadLink = !connected || !_ble.isConnected;
    if (deadLink) {
      // A silent `isConnected` drop emits no connectionState event, so this
      // release is the only place that can retire the dead link. Keeping
      // `connected = true` makes offline paths (`_tryAutoConnectBoundDevice`,
      // `_canRetryBoundConnection`, `canStartRecording`) treat it as live.
      connected = false;
      _acceptDeviceInfo = false;
      if (phase == AppPhase.connecting ||
          phase == AppPhase.ready ||
          phase == AppPhase.busy) {
        phase = AppPhase.idle;
      }
    } else if (phase == AppPhase.connecting) {
      phase = AppPhase.idle;
    }
    if (!boundToAttempt) return;
    statusMessage = '快捷录音未开始';
    errorMessage = '连接已断开，请重新连接后重试';
    notifyListeners();
  }

  bool _isRecordingShortcutCurrent(int epoch) =>
      !_disposed &&
      _recordingShortcutPending &&
      epoch == _recordingShortcutEpoch;

  void _startRecordingShortcutScanTimeout(int requestEpoch) {
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = Timer(recordingShortcutScanTimeout, () {
      if (!_isRecordingShortcutCurrent(requestEpoch) ||
          _recordingShortcutConnecting) {
        return;
      }
      _failRecordingShortcut('未在 30 秒内找到已绑定的录音豆，请靠近设备后重试');
    });
  }

  void _finishRecordingShortcut() {
    _recordingShortcutEpoch++;
    _recordingShortcutPending = false;
    _recordingShortcutConnecting = false;
    _recordingShortcutConnectEpoch = null;
    _recordingShortcutConnectDeviceId = null;
    _recordingShortcutConnectDeviceMac = null;
    _recordingShortcutTargetId = null;
    _recordingShortcutTargetMac = null;
    _recordingShortcutTargetKnown = false;
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = null;
  }

  void _failRecordingShortcut(String message) {
    _finishRecordingShortcut();
    statusMessage = '快捷录音未开始';
    errorMessage = message;
    notifyListeners();
  }

  /// Returns null when there was no shortcut request, true for success/no-op,
  /// and false when the BLE start command failed.
  Future<bool?> _runPendingRecordingShortcutIfReady() async {
    if (!_recordingShortcutPending || _recordingShortcutStarting) return null;
    if (recording) {
      _finishRecordingShortcut();
      statusMessage = '录音中';
      notifyListeners();
      return true;
    }
    if (!connected || !_ble.isConnected) return null;
    if (_wifiExportBlocksRecording) {
      _failRecordingShortcut('正在导出录音，暂时无法开始新的录音');
      return false;
    }
    if (blocksNewTake) {
      _failRecordingShortcut(
        _finalizingInProgress ? '录音正在保存，请稍后再按一次操作按钮' : '设备正忙，请稍后再按一次操作按钮',
      );
      return false;
    }

    _finishRecordingShortcut();
    _recordingShortcutStarting = true;
    try {
      final started = await _startRecordChecked();
      if (!started && !_disposed && !_explicitDisconnect) {
        statusMessage = '快捷录音未开始';
        notifyListeners();
      }
      return started;
    } finally {
      _recordingShortcutStarting = false;
    }
  }

  Future<void> _tryAutoConnectBoundDevice(List<ScannedDevice> scanned) async {
    if (!bound ||
        connected ||
        phase == AppPhase.connecting ||
        _ble.isConnecting ||
        // The user disconnected on purpose. `forceDisconnect` stops the scan,
        // but a result batch already in flight on the stream still lands here;
        // it must not reconnect (and, once the link is up, clear) that window.
        _explicitDisconnect) {
      return;
    }
    final saved = lastKnownDevice;
    if (saved == null) return;

    ScannedDevice? target;
    for (final candidate in scanned) {
      final sameId = candidate.id == saved.id;
      final sameMac =
          saved.macAddress != null &&
          candidate.macAddress != null &&
          candidate.macAddress == saved.macAddress;
      if (sameId || sameMac) {
        target = candidate;
        break;
      }
    }
    if (target == null) return;

    await connect(target);
  }

  /// Field-by-field comparison of two scan batches.
  ///
  /// [ScannedDevice] has no value equality, so a rebuilt batch of identical
  /// advertisements is never `==` to the previous one. The scan listener uses
  /// this to suppress redundant `notifyListeners()` calls. Every field that can
  /// reach the UI (the dBm in the scan sheet, the menu bar candidate key) or
  /// the auto-connect/bind decision participates.
  ///
  /// **When a `ScannedDevice` field is added, add it here too** — otherwise a
  /// change that only touches that field will not refresh the UI.
  static bool _sameScanResults(List<ScannedDevice> a, List<ScannedDevice> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.id != y.id ||
          x.name != y.name ||
          x.rssi != y.rssi ||
          x.advName != y.advName ||
          x.productCode != y.productCode ||
          x.serviceUuid != y.serviceUuid ||
          x.macAddress != y.macAddress ||
          x.deviceColor != y.deviceColor ||
          x.channelId != y.channelId ||
          x.isBoundAdvertised != y.isBoundAdvertised ||
          x.isD3200 != y.isD3200 ||
          x.manufacturerMark != y.manufacturerMark) {
        return false;
      }
    }
    return true;
  }

  /// Snapshots the current device state and queues it for serial persistence.
  ///
  /// Every persistence trigger goes through this one entry point. The snapshot
  /// is taken now, not when the write runs; the queue coalesces superseded
  /// snapshots and writes in order, so a fast A→B switch always ends with B on
  /// disk even if A's write is still in flight.
  void _scheduleDevicePersist() {
    if (_disposed) return;
    final d = activeDevice ?? lastKnownDevice;
    // Only persist battery/info that provably belongs to the saved device;
    // DeviceStore rejects a mismatched `infoDeviceId` as a second guard.
    final model = infoForDevice(d?.id);
    _devicePersist.schedule((
      bound: bound,
      device: d,
      info: d == null ? null : model,
      infoDeviceId: d != null && model != null ? d.id : null,
    ));
  }

  Future<void> _writeDeviceSnapshot(_DeviceSnapshot snapshot) async {
    if (_disposed) return;
    final d = snapshot.device;
    if (d == null && !snapshot.bound) {
      await DeviceStore.clear();
      return;
    }
    await DeviceStore.save(
      bound: snapshot.bound,
      device: d,
      info: snapshot.info,
      infoDeviceId: snapshot.infoDeviceId,
    );
  }

  /// Awaits the serial device-persistence queue. Test-only: production never
  /// needs to wait, the queue owns ordering on its own.
  @visibleForTesting
  Future<void> get devicePersistenceIdle => _devicePersist.idle;

  /// Awaits the startup transcript load (unawaited by the constructor).
  ///
  /// Test-only: callers that seed/observe persisted transcripts must wait for
  /// the merge before asserting, since [recordingView] is synchronous.
  @visibleForTesting
  Future<void> get transcriptsReady => _transcriptsLoaded;

  /// Test-only entry to the single transcript write path.
  ///
  /// The strict branch is defensive (the WAV cleanup refuses before it can
  /// run), so a direct entry is the only way to pin that a strict caller still
  /// observes the refusal.
  @visibleForTesting
  Future<void> persistTranscriptsForTesting({bool strict = false}) =>
      _persistTranscripts(strict: strict);

  Future<void> _loadPersistedTranscripts() async {
    _transcriptsLoadPending = true;
    try {
      final result = await TranscriptStore.loadResult();
      _transcriptsLoadFailed = !result.ok;
      if (!result.ok) {
        notifyListeners();
        return;
      }
      final saved = result.data;
      String renamePath(String path) => _transcriptRenames[path] ?? path;
      // Merge so a transcript completed during startup is never overwritten,
      // while local deletions/renames from the load window stay authoritative.
      for (final entry in saved.byPath.entries) {
        final src = entry.key;
        if (_transcriptDeletedPaths.contains(src)) continue;
        final dest = renamePath(src);
        if (_transcriptDeletedPaths.contains(dest)) continue;
        if (dest != src) {
          if (transcriptsByPath.containsKey(dest)) continue;
          transcriptsByPath[dest] = entry.value;
        } else {
          transcriptsByPath.putIfAbsent(src, () => entry.value);
        }
      }
      for (final entry in saved.byFileId.entries) {
        if (_transcriptDeletedFileIds.contains(entry.key)) continue;
        transcriptsByFileId.putIfAbsent(entry.key, () => entry.value);
      }
      void mergeAliasPath(String src, Map<String, String> aliasMap) {
        if (_transcriptDeletedPaths.contains(src)) return;
        final dest = renamePath(src);
        if (_transcriptDeletedPaths.contains(dest)) return;
        final blocked = <String>{
          ...?_transcriptDeletedAliasSpeakersByPath[src],
          ...?_transcriptDeletedAliasSpeakersByPath[dest],
        };
        final filtered = <String, String>{
          for (final entry in aliasMap.entries)
            if (!blocked.contains(entry.key) &&
                entry.value.trim().isNotEmpty)
              entry.key: entry.value,
        };
        if (filtered.isEmpty) return;
        final existing = speakerAliasesByPath[dest];
        if (existing == null) {
          speakerAliasesByPath[dest] = filtered;
        } else {
          for (final entry in filtered.entries) {
            existing.putIfAbsent(entry.key, () => entry.value);
          }
        }
      }

      for (final entry in saved.aliasesByPath.entries) {
        mergeAliasPath(entry.key, entry.value);
      }
      for (final entry in saved.aliasesByFileId.entries) {
        final id = entry.key;
        if (_transcriptDeletedFileIds.contains(id)) continue;
        final blocked =
            _transcriptDeletedAliasSpeakersByFileId[id] ?? const <String>{};
        final filtered = <String, String>{
          for (final item in entry.value.entries)
            if (!blocked.contains(item.key) &&
                item.value.trim().isNotEmpty)
              item.key: item.value,
        };
        if (filtered.isEmpty) continue;
        final existing = speakerAliasesByFileId[id];
        if (existing == null) {
          speakerAliasesByFileId[id] = filtered;
        } else {
          for (final item in filtered.entries) {
            existing.putIfAbsent(item.key, () => item.value);
          }
        }
      }
      String mapMetadataKey(String key) {
        if (!key.startsWith('path:')) return key;
        final old = key.substring(5);
        final renamed = _transcriptRenames[old];
        return renamed == null ? key : 'path:$renamed';
      }

      bool deletedMetadata(String key) =>
          _transcriptDeletedMetadataKeys.contains(key) ||
          (key.startsWith('path:') &&
              _transcriptDeletedPaths.contains(key.substring(5)));
      for (final entry in saved.metadata.entries) {
        final src = entry.key;
        if (deletedMetadata(src)) continue;
        final dest = mapMetadataKey(src);
        if (deletedMetadata(dest)) continue;
        _transcriptMetadata.putIfAbsent(dest, () => entry.value);
      }
      bool deletedTranslation(String key) =>
          _transcriptDeletedTranslationKeys.contains(key) ||
          (key.startsWith('path:') &&
              _transcriptDeletedPaths.contains(key.substring(5)));
      for (final entry in saved.translations.entries) {
        final src = entry.key;
        if (deletedTranslation(src)) continue;
        final dest = mapMetadataKey(src);
        if (deletedTranslation(dest)) continue;
        final metadata = _transcriptMetadata[dest];
        if (metadata?.revision == entry.value.sourceRevision) {
          _recordingTranslations.putIfAbsent(dest, () => entry.value);
        }
      }
      notifyListeners();
    } finally {
      _transcriptsLoadPending = false;
      _clearTranscriptLoadTombstones();
    }
  }

  Future<void> _persistTranscripts({bool strict = false}) async {
    await _transcriptsLoaded;
    // The startup load merges the stored table into memory. When it could not
    // read/adopt the file, the in-memory table never saw the stored bytes, and
    // `TranscriptStore.save` replaces the file wholesale (`.tmp` + rename) — it
    // never merges. Writing here would destroy a library this process never
    // read, so fail closed for every caller: skip the write, keep the in-memory
    // table usable for the current run, and let a strict caller observe the
    // refusal. The stored file stays byte-identical.
    if (_transcriptsLoadFailed) {
      const reason = '转写库读取失败，已停止写盘';
      logAppError(reason, StateError('transcripts.json unreadable'));
      if (strict) throw StateError(reason);
      return;
    }
    await TranscriptStore.save(
      byPath: transcriptsByPath,
      byFileId: transcriptsByFileId,
      aliasesByPath: speakerAliasesByPath,
      aliasesByFileId: speakerAliasesByFileId,
      metadata: _transcriptMetadata,
      translations: _recordingTranslations,
      strict: strict,
    );
  }

  /// Samples the per-slice `[RState]` line: 160 B slices arrive at ~50 Hz and
  /// an unconditional stderr write per slice is a log storm.
  int _rstateLogTicks = 0;

  /// Progress-only realtime updates are coalesced to 150 ms. Slice ingest runs
  /// at ~50 Hz and every `notifyListeners()` rebuilds every `context.watch`
  /// subtree; state edges (active/file/finalize/gaps/message/integrity) still
  /// notify immediately.
  ///
  /// This is a leading + trailing throttle, not a debounce: the first progress
  /// update outside the window notifies now, and updates inside the window
  /// coalesce into one trailing notify that fires when the window ends — while
  /// the burst is still running. A debounce would be starved for the whole
  /// take and leave `bytesReceived` frozen on screen.
  DateTime? _lastRealtimeNotifyAt;
  Timer? _realtimeNotifyTail;
  static const Duration _realtimeNotifyInterval = Duration(milliseconds: 150);

  void _onRealtimeState(RealtimeStreamState s) {
    final previous = realtimeState;
    // Narrow-signal hooks must see every transport edge, including the early
    // returns below (take superseded / owner mismatch): the self-test and the
    // live level are not owned by a session projection.
    _selfTest.onRealtimeState(s);    if (s.active) {
      _liveLevelTakeToken = s.takeToken;
    } else if (previous.active) {
      // Only this take's transport end clears the level; another take's final
      // says nothing about the audio that was just shown.
      final ended = s.takeToken;
      if (ended == null ||
          _liveLevelTakeToken == null ||
          ended == _liveLevelTakeToken) {
        _liveLevelMeter.reset();
      }
    }
    final stateChanged =
        s.active != previous.active ||
        s.fileId != previous.fileId ||
        s.path != previous.path ||
        s.finalizeReason != previous.finalizeReason ||
        s.sequenceGaps != previous.sequenceGaps ||
        s.resumedSession != previous.resumedSession ||
        s.messageKey != previous.messageKey ||
        s.integritySuspect != previous.integritySuspect ||
        s.identityUnproven != previous.identityUnproven ||
        s.takeToken != previous.takeToken ||
        s.quarantinedPath != previous.quarantinedPath;
    _rstateLogTicks++;
    if (stateChanged || _rstateLogTicks % 100 == 1) {
      stderr.writeln(
        '[RState] active=${s.active} file=${s.fileId} '
        'bytes=${s.bytesReceived} msg=${s.message}',
      );
    }
    // A byte increase from *this* take is live evidence even when the start
    // completed asynchronously after the pause frame. Bytes carried over from
    // the previous take (`_received = offset` on resume, or a final state) do
    // not count.
    if (s.bytesReceived > previous.bytesReceived &&
        _realtimeStateBelongsToCurrentTake(s)) {
      _takeLiveEvidenceEpoch = _takeEpoch;
    }
    // A non-App status 2 is only a short-lived claim; new bytes, a stream edge,
    // or a finalize proves the take moved on, so drop the pending claim. A
    // trailing delivery that only catches up to the synchronous arm-time
    // baseline is pre-pause audio and must not cancel the claim.
    final changedBytes = s.bytesReceived != previous.bytesReceived;
    final catchUp =
        s.bytesReceived > previous.bytesReceived &&
        s.bytesReceived <= _pauseClaimBytes;
    if ((changedBytes && !catchUp) ||
        s.active != previous.active ||
        s.finalizeReason != null) {
      _cancelPauseClaim();
    }
    if (!s.active &&
        s.finalizeReason == RealtimeStreamState.takeSupersededFinalizeReason) {
      // The stream replaced a live session for this file id with a newer take.
      // The old bytes are quarantined by the fresh open that follows and are
      // never published, so nothing about them may drive a device delete or
      // stay in the local catalog as if it still described the new take.
      realtimeState = s;
      _currentRecording?.finalizing = false;
      // 被顶掉的 take 的音频流到此为止：先给 ASR 服务发 stop（先吐尾窗再整段
      // 精修），并把该 token 的实时 partial 清掉（token 边沿立即通知）。
      final supersededToken = s.takeToken;
      if (asrEnabled && supersededToken != null && supersededToken > 0) {
        _asr.stopTake(supersededToken);
      }
      if (supersededToken != null && _livePartialTakeToken == supersededToken) {
        _clearLivePartial(immediate: true);
      }
      final supersededId = s.fileId;
      if (supersededId != null) {
        _invalidateReusedFilePresentation(supersededId);
        final oldTake =
            _takeIdentity.identityForToken(s.takeToken ?? -1) ??
            _takeIdentity.identityForFile(supersededId);
        _retireDeleteStateForReusedFile(supersededId);
        final candidateNewToken = _appTake?.token ?? _takeToken;
        _retireAsrOwnershipForReusedFile(
          supersededId,
          oldToken: supersededToken ?? oldTake?.token,
          newToken:
              candidateNewToken != null &&
                  candidateNewToken != supersededToken
              ? candidateNewToken
              : null,
        );
        unawaited(
          _retireLocalSidecarsForReusedFile(supersededId, oldTake: oldTake),
        );
      }
      _scheduleQueuedStartFlush();
      notifyListeners();
      return;
    }
    final reusedId = s.fileId;
    if (reusedId != null &&
        s.quarantinedPath != null &&
        (previous.quarantinedPath != s.quarantinedPath ||
            previous.fileId != reusedId)) {
      // A fresh open moved an older take's export. The catalogue projection
      // must stop presenting the old derived files under this id even when the
      // new session is not proven to target it: the stream already quarantined
      // them, so the rows are pure stale presentation.
      _invalidateReusedFilePresentation(reusedId);
      // quarantine 边沿：旧音频已退役，还挂在界面上的实时 partial 同样是
      // 陈旧展示，一并清掉（节流语义内通知）。
      _clearLivePartial();
      // Only retire the old delete intent/sidecars when the new session is
      // *proven* to target this id: a device/background session picked from the
      // newest-file fallback (no 1A06/current-transport report) must not
      // consume a previous take's pending delete.
      final provenReuse = _streamFreshReuseIsProven(s, reusedId);
      if (!provenReuse) {
        stderr.writeln(
          '[MicMode] keep delete state for $reusedId: fresh open has no '
          'current-transport proof',
        );
      } else {
        final oldTake =
            _takeIdentity.identityForToken(previous.takeToken ?? -1) ??
            _takeIdentity.identityForFile(reusedId);
        _retireDeleteStateForReusedFile(reusedId);
        final candidateOldToken = previous.takeToken ?? oldTake?.token;
        final newStreamToken = s.takeToken;
        _retireAsrOwnershipForReusedFile(
          reusedId,
          oldToken:
              candidateOldToken != null &&
                  (newStreamToken == null ||
                      candidateOldToken != newStreamToken)
              ? candidateOldToken
              : null,
          newToken: newStreamToken,
        );
        if (playingFileId == reusedId ||
            (playingPath != null &&
                ExportCatalog.fileIdFromPath(playingPath!) == reusedId)) {
          unawaited(stopPlayback());
        }
        unawaited(
          _retireLocalSidecarsForReusedFile(reusedId, oldTake: oldTake),
        );
      }
    }
    if (!s.active && s.finalizeReason != null) {
      if (s.finalizeReason == 'done') {
        // The adopted device take finished. Only *its* done may end the
        // App-stop wait: the old App take's done arrives just as often and
        // clearing on it would put a following device status 1 back on the
        // no-op path the fallback then kills.
        if (s.takeToken != null && s.takeToken == _stopDeviceTakeToken) {
          _clearAppStopWait();
        }
        _handleRealtimeDoneForDeviceDelete(s);
      } else {
        _invalidateAppTakeOnUnfinishedFinal(s);
      }
      final finalToken = s.takeToken;
      if (finalToken != null && finalToken < 0) {
        // Device/background sessions have no delete ownership; record the
        // terminal identity so a later same-id start cannot resume them. A
        // device-confirmed pause settle is not a boundary: `paused` stays
        // resumable (the policy still requires proof), while a real stop or
        // any other final is terminal. Status 0 has already written
        // `finalized` for the same token and the store's phase rank keeps it.
        final pauseFinal = s.finalizeReason == 'recording_paused';
        _journalTake(
          token: finalToken,
          owner: _ownerForToken(finalToken),
          phase: s.finalizeReason == 'done'
              ? TakePhase.finalized
              : pauseFinal
              ? TakePhase.paused
              : TakePhase.superseded,
          fileId: s.fileId,
          exactPath: s.path,
          identityUnproven: s.identityUnproven,
        );
        _sessionTokenOwners.remove(finalToken);
      }
    }
    if (s.active && s.fileId != null) {
      // A live file that names a pending delete candidate during the pre-start
      // drain proves the device is using that file (or reused the id); the
      // delete intent can never be safe under the new take.
      _discardDeleteCandidateReusedByTake(s.fileId);
      // Only a session this App take opened may claim the take's file id. A
      // non-null stream token for another take (a device-key/older take that
      // still reports live for a reused id) must not bind it.
      final expectedToken = _appTake?.token ?? _takeToken;
      if (s.takeToken == null ||
          expectedToken == null ||
          s.takeToken == expectedToken) {
        _bindAppTakeOnRealtimeActive(s.fileId!);
      } else {
        stderr.writeln(
          '[MicMode] keep live file ${s.fileId}: stream token ${s.takeToken} '
          'is not App take $expectedToken',
        );
      }
      final liveToken = s.takeToken;
      if (liveToken != null) {
        final take = _appTake;
        final known = _takeIdentity.identityForToken(liveToken);
        final isAppTake = take != null && liveToken == take.token;
        if (!isAppTake && liveToken == _takeToken) {
          // A device/background take has no `_AppTake` to bind it: its first
          // live edge is the in-process binding. An inventory requested before
          // this instant belongs to the previous transport and cannot supply
          // this take's duration.
          _takeBoundAtElapsed ??= _deleteClock.elapsed;
        }
        final takeOwner = isAppTake ? TakeOwner.app : _ownerForToken(liveToken);
        _journalTake(
          token: liveToken,
          owner: takeOwner,
          phase: TakePhase.live,
          fileId: s.fileId,
          startedAt: isAppTake ? take.startedAt : known?.startedAt,
          preStartIds: isAppTake ? take.preStartIds : const <int>{},
          exactPath: s.path,
          fileIdWasPreExisting: isAppTake ? take.fileIdWasPreExisting : false,
          identityUnproven: s.identityUnproven,
        );
        if (takeOwner == TakeOwner.app && s.fileId != null) {
          _claimAsrFileOwner(s.fileId!, liveToken);
        }
      }
    }
    if (s.fileId != null || s.path != null) {
      final owner = _sessionForReference(
        RecordingReference(fileId: s.fileId, path: s.path),
      );
      if (owner != null && owner.id != _currentSessionId) {
        if (s.path != null && s.bytesReceived > 0 && !s.active) {
          _registerExportedPaths([s.path!]);
          final key = _recordingKey(path: s.path);
          _finalizingRecordings.add(key);
          unawaited(
            _autoConvertExportToWav(
              s.path!,
              takeToken: s.takeToken,
            ).whenComplete(() {
              _finalizingRecordings.remove(key);
              notifyListeners();
            }),
          );
        }
        notifyListeners();
        return;
      }
    }
    final wasActive = realtimeState.active;
    final transportEnded = wasActive && !s.active;
    realtimeState = s;
    if (s.active && s.path != null && s.bytesReceived > 0) {
      final livePath = s.path!;
      if (_liveStoragePath != livePath) {
        _liveStoragePath = livePath;
        _liveStorageLength = null;
      }
    } else if (transportEnded) {
      _liveStoragePath = null;
      _liveStorageLength = null;
    }
    _bindCurrentRecording(fileId: s.fileId, path: s.path);
    if (s.path != null && s.bytesReceived > 0) {
      final path = s.path!;
      if (_registeredLivePath != path) {
        _registeredLivePath = path;
        _registerExportedPaths([path]);
      } else {
        // Keep the leading + trailing refresh scheduling of every slice: the
        // recount throttle lives in `_scheduleLocalStorageRefresh`, not in the
        // catalog rebuild.
        _scheduleLocalStorageRefresh();
      }
    }
    if (transportEnded) {
      // `finalizing` means exactly one thing: status 0 arrived while this live
      // transport was still up. It must end with the transport, never with the
      // local WAV conversion — that conversion can take 6–15 s and is tracked
      // by `_finalizingRecordings` instead. Clearing it here is what makes a
      // new start possible (or queued) the moment the stream is over.
      _currentRecording?.finalizing = false;
      // 传输结束边界：给 ASR 服务发 stop（暂停的 settle 不算结束，session
      // 继续挂着等待恢复），并清掉实时 partial（token/final 边沿之外，
      // transport 边沿按设计立即结束草稿展示，等 final 落库后由 stored 接管）。
      final endedToken = s.takeToken;
      if (asrEnabled &&
          endedToken != null &&
          endedToken > 0 &&
          s.finalizeReason != 'recording_paused') {
        _asr.stopTake(endedToken);
      }
      _clearLivePartial();
      _scheduleQueuedStartFlush();
    }
    // Any finalize — including a path-less suspect finalize that arrives after
    // the disconnect handler already reset realtimeState (so wasActive is
    // false) — must recount once now. Otherwise the storage strip can stay at
    // the pre-disconnect value until an unrelated later event. This stays after
    // `_registerExportedPaths` so it cancels the trailing timer that a normal
    // take-end registration just armed.
    if (transportEnded || (!s.active && s.finalizeReason != null)) {
      _scheduleLocalStorageRefresh(immediate: true);
    }
    // When a session finishes with data, keep the path listed for playback.
    if (!s.active && s.path != null && s.bytesReceived > 0) {
      final finishedPath = s.path!;
      final finishedKey = _recordingKey(path: finishedPath);
      _finalizingRecordings.add(finishedKey);
      unawaited(
        _autoConvertExportToWav(
          finishedPath,
          takeToken: s.takeToken,
        ).whenComplete(() {
          _finalizingRecordings.remove(finishedKey);
          notifyListeners();
        }),
      );
      statusMessage =
          '实时录音已保存 ${s.path!.split('/').last}（${(s.bytesReceived / 1024).toStringAsFixed(1)} KB）';
    } else if (transportEnded) {
      // A stream that ends without data never produces a WAV finalize step.
      _scheduleAutoTransferMissing();
    }
    final now = _now();
    final lastNotify = _lastRealtimeNotifyAt;
    if (stateChanged ||
        lastNotify == null ||
        now.difference(lastNotify) >= _realtimeNotifyInterval) {
      // An immediate edge supersedes a pending tail: the state it would have
      // published is already included in this notify.
      _realtimeNotifyTail?.cancel();
      _realtimeNotifyTail = null;
      _lastRealtimeNotifyAt = now;
      notifyListeners();
    } else {
      _scheduleRealtimeNotifyTail(now);
    }
  }

  /// Schedules the single trailing notify for progress-only updates.
  ///
  /// This is deliberately not cancel + re-arm: with a 50 Hz producer the tail
  /// would be pushed out forever. Only one timer may exist; the callback
  /// verifies its own identity first, then clears the slot before touching
  /// state so a cancelled/replaced timer can never publish.
  void _scheduleRealtimeNotifyTail(DateTime now) {
    if (_disposed || _realtimeNotifyTail != null) return;
    final last = _lastRealtimeNotifyAt;
    if (last == null) return;
    var delay = _realtimeNotifyInterval - now.difference(last);
    // `_now` is wall-clock injectable. A clock that moved backwards would
    // stretch the delay by the rollback amount; clamp it so the latest progress
    // lands at most one interval late, never an hour late.
    if (delay > _realtimeNotifyInterval) {
      delay = _realtimeNotifyInterval;
    } else if (delay.isNegative) {
      delay = Duration.zero;
    }
    late final Timer timer;
    timer = Timer(delay, () {
      if (!identical(_realtimeNotifyTail, timer)) return;
      _realtimeNotifyTail = null;
      if (_disposed) return;
      _lastRealtimeNotifyAt = _now();
      notifyListeners();
    });
    _realtimeNotifyTail ??= timer;
  }

  /// Cancels a pending trailing notify and forgets the throttle baseline.
  ///
  /// Called when the live state is reset wholesale (disconnect, explicit
  /// disconnect, dispose): the next state must notify immediately instead of
  /// inheriting an old window. The live partial belongs to the same wholesale
  /// reset — a draft from the previous link must never survive into the next
  /// one (坑 28 同类：跨边界状态清零).
  void _resetRealtimeNotifyThrottle() {
    _realtimeNotifyTail?.cancel();
    _realtimeNotifyTail = null;
    _lastRealtimeNotifyAt = null;
    _livePartialTakeToken = null;
    _livePartialText = '';
  }

  // ── 实时转写（在线 ASR 服务）──────────────────────────────────────────
  //
  // partial 只进这里的私有字段与 [recordingView] 的 text 组装点；绝不写
  // [statusMessage]（home subtitle / 菜单栏 25-key 快照消费该字段）。服务
  // 的死活不进任何录音 gate，transcript 也不产生任何删除证据。

  /// 当前正在展示的实时初稿所属的 App take token（null = 无草稿）。
  int? _livePartialTakeToken;
  String _livePartialText = '';

  /// fileId → 写入过 final 的 take token，用于同一 file 暂停续录时的
  /// 前后段拼接判定。只做展示/落库合并，不参与删除决策。
  final Map<int, int> _asrFinalTokenByFileId = {};
  static const int _asrFinalTokenMaxEntries = 64;

  /// fileId → newest positive App token proven to own its current bytes.
  ///
  /// Supplements the journal: the stream/1A06 binding records the owner as
  /// soon as a take binds a file, so an earlier take's delayed final cannot
  /// overwrite a reused file even when the journal writes lag behind.
  final Map<int, int> _asrFileOwnerTokenByFileId = {};

  /// fileId → highest token retired when the id was reused for a new take.
  ///
  /// Any final token at or below the floor belongs to the old bytes and is
  /// rejected; a later App take has a strictly larger monotonic token.
  final Map<int, int> _asrFileReuseFloorByFileId = {};

  void _claimAsrFileOwner(int fileId, int token) {
    if (fileId <= 0 || token <= 0) return;
    final floor = _asrFileReuseFloorByFileId[fileId];
    if (floor != null && token <= floor) return;
    final existing = _asrFileOwnerTokenByFileId[fileId];
    if (existing != null && token <= existing) return;
    _asrFileOwnerTokenByFileId[fileId] = token;
    while (_asrFileOwnerTokenByFileId.length > _asrFinalTokenMaxEntries) {
      _asrFileOwnerTokenByFileId.remove(_asrFileOwnerTokenByFileId.keys.first);
    }
  }

  /// Retires the per-file ASR ownership when [fileId] now names new bytes.
  ///
  /// The old take's final (at or below the recorded floor) must be rejected,
  /// while a new positive App token may claim the reused file again.
  void _retireAsrOwnershipForReusedFile(
    int fileId, {
    int? oldToken,
    int? newToken,
  }) {
    final retainedToken = (newToken != null && newToken > 0) ? newToken : null;
    var prior = 0;
    void consider(int? token) {
      if (token != null &&
          token > 0 &&
          token != retainedToken &&
          token > prior) {
        prior = token;
      }
    }

    consider(oldToken);
    consider(_asrFileOwnerTokenByFileId[fileId]);
    consider(_asrFinalTokenByFileId[fileId]);
    if (prior > 0) {
      final existing = _asrFileReuseFloorByFileId[fileId] ?? 0;
      if (prior > existing) _asrFileReuseFloorByFileId[fileId] = prior;
      while (_asrFileReuseFloorByFileId.length > _asrFinalTokenMaxEntries) {
        _asrFileReuseFloorByFileId.remove(
          _asrFileReuseFloorByFileId.keys.first,
        );
      }
    }
    if (_asrFileOwnerTokenByFileId[fileId] != retainedToken) {
      _asrFileOwnerTokenByFileId.remove(fileId);
    }
    if (_asrFinalTokenByFileId[fileId] != retainedToken) {
      _asrFinalTokenByFileId.remove(fileId);
    }
    if (retainedToken != null) {
      _claimAsrFileOwner(fileId, retainedToken);
    }
  }

  /// Read-only view of the App-take provenance map.
  ///
  /// Local transcription never writes here (no token to prove); tests use this
  /// to assert exactly that.
  @visibleForTesting
  int? asrFinalTokenFor(int fileId) => _asrFinalTokenByFileId[fileId];

  /// Live partial / final 的通知复用既有 150 ms leading+trailing 节流；
  /// [immediate] 用于 token 边沿与 final 边沿（立即通知并顶掉尾随定时器）。
  void _notifyLivePartialUpdate({required bool immediate}) {
    if (_disposed) return;
    final now = _now();
    final lastNotify = _lastRealtimeNotifyAt;
    if (immediate ||
        lastNotify == null ||
        now.difference(lastNotify) >= _realtimeNotifyInterval) {
      // An immediate edge supersedes a pending tail: the state it would have
      // published is already included in this notify.
      _realtimeNotifyTail?.cancel();
      _realtimeNotifyTail = null;
      _lastRealtimeNotifyAt = now;
      notifyListeners();
    } else {
      _scheduleRealtimeNotifyTail(now);
    }
  }

  /// 清空实时初稿。有草稿时按节流语义补一次通知；调用方多在状态边沿
  /// （自身已立即 notify），此时节流窗口只是补位，不会重复刷。
  void _clearLivePartial({bool immediate = false}) {
    final had = _livePartialTakeToken != null || _livePartialText.isNotEmpty;
    _livePartialTakeToken = null;
    _livePartialText = '';
    if (had) _notifyLivePartialUpdate(immediate: immediate);
  }

  void _handleAsrEvent(AsrEvent event) {
    if (_disposed || !asrEnabled) return;
    if (event.isError) {
      // ASR 服务的运行错误只记日志：转写失败绝不打扰录音主流程。
      stderr.writeln(
        '[Asr] error token=${event.takeToken} code=${event.code ?? "unknown"}',
      );
      return;
    }
    // App 只消费当前 App take 的事件；旧 token（含 ASR 服务精修期间的慢
    // final 走 partial 路径）一律静默丢弃，防止跨 take 污染（坑 28/34）。
    final expectedToken = _appTake?.token ?? _takeToken;
    if (event.isPartial) {
      if (expectedToken == null || event.takeToken != expectedToken) return;
      final text = event.text?.trim() ?? '';
      if (text.isEmpty) return;
      final tokenEdge = _livePartialTakeToken != event.takeToken;
      _livePartialTakeToken = event.takeToken;
      _livePartialText = text;
      _notifyLivePartialUpdate(immediate: tokenEdge);
      return;
    }
    if (event.isFinal) _handleAsrFinal(event);
  }

  /// final 落库：A1 门禁只读消费 take identity（不写 journal、不触删除
  /// 策略），byPath+byFileId 双 key，经 [_persistTranscripts] 单入口写盘。
  void _handleAsrFinal(AsrEvent event) {
    // 门禁：只有身份台账里登记过的 App take 才允许落库（含精修完成晚于
    // 下一个 take 开始的旧 token——台账里仍有身份即放行；identityUnproven
    // 的 take 同样过这道门，只是身份本身没有删除所有权）。
    final identity = _takeIdentity.identityForToken(event.takeToken);
    if (identity == null || identity.owner != TakeOwner.app) {
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: no App take identity',
      );
      return;
    }
    final text = event.text?.trim() ?? '';
    final shownToken = _livePartialTakeToken;
    if (shownToken == event.takeToken) {
      _clearLivePartial(immediate: true);
    }
    if (text.isEmpty) {
      // 无有效文本（过短/静音）：没有可落库的内容，到此为止。
      return;
    }
    final fileId = event.fileId ?? identity.fileId;
    if (fileId == null) {
      // 没有 fileId 就没有可靠的落库键（路径只信 localPathsByFileId），
      // fail-closed：放弃这一份 final，不写任何 only-path 的悬空记录。
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: no fileId to bind',
      );
      return;
    }
    // 归属按「fileId 当前由哪个 App take 写入」判定，绝不回退到滞后的全局
    // realtimeState/_currentRecording：新 take 尚未绑定文件时旧 take 的合法
    // final 必须落自己的文件；同一个 fileId 被新 take 复用后，旧 token 的
    // 迟到 final 不得覆盖新转写（跨 take 隔离）。
    final reuseFloor = _asrFileReuseFloorByFileId[fileId];
    if (reuseFloor != null && event.takeToken <= reuseFloor) {
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: file $fileId was '
        'reused (floor $reuseFloor)',
      );
      return;
    }
    var ownerToken = 0;
    void considerOwner(int? token) {
      if (token != null && token > ownerToken) ownerToken = token;
    }

    considerOwner(_asrFileOwnerTokenByFileId[fileId]);
    considerOwner(_asrFinalTokenByFileId[fileId]);
    final stored = _takeIdentity.identityForFile(fileId);
    if (stored != null && stored.owner == TakeOwner.app) {
      considerOwner(stored.token);
    }
    final currentTake = _appTake;
    if (currentTake != null &&
        (currentTake.fileId == fileId ||
            currentTake.announcedFileId == fileId)) {
      considerOwner(currentTake.token);
    }
    if (ownerToken > 0 && event.takeToken < ownerToken) {
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: file $fileId belongs '
        'to newer take $ownerToken',
      );
      return;
    }
    final path = localPathsByFileId[fileId];
    // 不同 token 的 final 绝不拼接：同一 fileId 只能是新 take 复用了旧 id，
    // 旧文本不属于本段。App 的暂停/恢复始终复用同一个 token，跨 token 只
    // 可能是另一个 take；同一 token 的重放/重连 final 也整体覆盖。
    transcriptsByFileId[fileId] = text;
    if (path != null) transcriptsByPath[path] = text;
    _asrFinalTokenByFileId[fileId] = event.takeToken;
    while (_asrFinalTokenByFileId.length > _asrFinalTokenMaxEntries) {
      _asrFinalTokenByFileId.remove(_asrFinalTokenByFileId.keys.first);
    }
    _claimAsrFileOwner(fileId, event.takeToken);
    stderr.writeln(
      '[Asr] final stored file=$fileId path=${path == null ? "-" : "yes"} '
      'len=${text.length} token=${event.takeToken}',
    );
    unawaited(_persistTranscripts());
    _notifyLivePartialUpdate(immediate: true);
  }

  // ── 本地文件转写（用户显式触发；与实时 take / PcmTap 完全隔离） ──

  /// 对一条已落盘的本地录音做一次事后转写（失败/取消不覆盖旧稿）。
  ///
  /// 守卫按序 fail-closed：退出中 → 已有任务 → 全局本地变更门 → 加密态 →
  /// 编号 → 目标 take 未结束 → 转写库读取失败。守卫通过后**先占位再
  /// await** [AsrService.openLocalTranscription]（Key 读取是异步的，否则
  /// 两次点击会同时通过 `value == null` 的并发守卫），不可用/取消/
  /// 异常统一在 `finally` 释放并补一次结束通知。
  Future<LocalTranscriptionOutcome> transcribeLocalExport(String path) async {
    if (_disposed) return const LocalTranscriptionOutcome.failed('应用正在退出');
    if (localTranscription.value != null) {
      return const LocalTranscriptionOutcome.failed('已有转写任务在进行');
    }
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      return LocalTranscriptionOutcome.failed(mutationBlocked);
    }
    if (ExportCatalog.isEncryptedRawPath(path)) {
      return const LocalTranscriptionOutcome.failed('加密未解密，无法转写');
    }
    final fileId = ExportCatalog.fileIdFromPath(path);
    if (fileId == null) {
      return const LocalTranscriptionOutcome.failed('无法识别录音编号');
    }
    try {
      _requireFinishedRecording(path);
    } on StateError catch (error) {
      return LocalTranscriptionOutcome.failed(error.message);
    }
    if (_transcriptsLoadFailed) {
      return const LocalTranscriptionOutcome.failed('无法读取本地转写，请重启应用后重试');
    }
    _localTranscription.value = LocalTranscriptionProgress(
      fileId: fileId,
      path: path,
      starting: true,
    );
    notifyListeners(); // 开始边沿：本任务唯一一次
    String? localSecret;
    try {
      // The constructor starts `_loadPersistedTranscripts()` unawaited, so at
      // this point `_transcriptsLoadFailed` may still be the default `false`
      // while the stored table has not been read (a large transcripts.json
      // makes that window real; see the same join in `executeWavCleanup`).
      // Join the load before uploading, then re-check: if it failed, the merge
      // never happened and `_persistTranscripts` would write a table that
      // never saw the stored bytes (and would also miss the `file:<id>`
      // metadata needed for the revision bump). The job is claimed before
      // this await on purpose — joining the load before the claim would
      // reopen the double-start race.
      await _transcriptsLoaded;
      if (_disposed || (_localTranscription.value?.cancelling ?? false)) {
        return const LocalTranscriptionOutcome(
          status: LocalTranscriptionStatus.cancelled,
          message: '已取消转写',
        );
      }
      if (_transcriptsLoadFailed) {
        return const LocalTranscriptionOutcome.failed('无法读取本地转写，请重启应用后重试');
      }
      final open = await _asr.openLocalTranscription();
      if (_disposed || (_localTranscription.value?.cancelling ?? false)) {
        return const LocalTranscriptionOutcome(
          status: LocalTranscriptionStatus.cancelled,
          message: '已取消转写',
        );
      }
      if (!open.isReady) {
        return LocalTranscriptionOutcome.failed(
          open.unavailableReason ?? '未配置 ASR 服务地址',
        );
      }
      final client = open.client!;
      localSecret = client.bearer;
      final text = await const LocalTranscriptionService().transcribe(
        path: path,
        settings: client.settings,
        upload: client.upload,
        onProgress: (uploaded, fraction) {
          // 晚到的进度绝不能写已 dispose 的 notifier。
          if (_disposed) return;
          final job = _localTranscription.value;
          if (job == null || job.path != path) return;
          _localTranscription.value = job.copyWith(
            uploadedChunks: uploaded,
            fraction: fraction,
            starting: false,
          );
        },
        isCancelled: () =>
            _disposed || (_localTranscription.value?.cancelling ?? false),
      );
      final trimmed = text.trim();
      if (trimmed.isEmpty) {
        return const LocalTranscriptionOutcome.failed('未识别到文字');
      }
      return await _applyLocalTranscript(
        fileId: fileId,
        path: path,
        text: trimmed,
      );
    } on LocalTranscriptionCancelled {
      return const LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.cancelled,
        message: '已取消转写',
      );
    } on LocalTranscriptionFailure catch (error) {
      return LocalTranscriptionOutcome.failed(
        redactAsrSecretText(error.message, secret: localSecret),
      );
    } on AsrTransportException catch (error) {
      return LocalTranscriptionOutcome.failed(
        redactAsrSecretText(error.message, secret: localSecret),
      );
    } catch (error) {
      final safe = redactAsrSecretText('$error', secret: localSecret);
      stderr.writeln('[Asr] local transcription failed: $safe');
      return LocalTranscriptionOutcome.failed('转写失败：$safe');
    } finally {
      if (!_disposed) {
        _localTranscription.value = null;
        notifyListeners(); // 结束边沿：成功/取消/失败/异常共用
      }
    }
  }

  /// 请求取消当前本地转写；只翻窄信号（UI 由 ValueListenableBuilder 刷新），
  /// 实际停止发生在下一个分块边界。
  void cancelLocalTranscription() {
    if (_disposed) return;
    final job = _localTranscription.value;
    if (job == null || job.cancelling) return;
    _localTranscription.value = job.copyWith(cancelling: true);
  }

  /// 双 key 落库（与 [_handleAsrFinal] 同形态）；只在已有 `file:<id>`
  /// metadata 时 revision+1，让旧译文因 sourceRevision 不匹配不再显示
  /// （译文数据保留）。不写也不删 `_asrFinalTokenByFileId`——provenance 只
  /// 属于 App take。持久化失败保留内存文本并返回 doneUnpersisted。
  Future<LocalTranscriptionOutcome> _applyLocalTranscript({
    required int fileId,
    required String path,
    required String text,
  }) async {
    transcriptsByFileId[fileId] = text;
    transcriptsByPath[path] = text;
    final key = _recordingKey(fileId: fileId, path: path);
    final metadata = _transcriptMetadata[key];
    if (metadata != null) {
      _transcriptMetadata[key] = TranscriptMetadata(
        provider: metadata.provider,
        sourceLanguage: metadata.sourceLanguage,
        revision: metadata.revision + 1,
      );
    }
    try {
      await _persistTranscripts(strict: true);
      return LocalTranscriptionOutcome.done(text);
    } catch (error) {
      stderr.writeln('[Asr] local transcript persist failed: $error');
      return LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.doneUnpersisted,
        message: '已转写但无法写入本地转写库，重启后可能丢失',
        text: text,
      );
    }
  }

  /// ASR 服务会话丢失（未按 stop 关停）= session-lost 信号：清实时 partial、
  /// 放弃 in-flight final（fail-closed），绝不影响录音状态机。
  void _onAsrHealthChanged() {
    if (_disposed || !asrEnabled) return;
    if (_asr.health.value == AsrServiceHealth.failed) {
      stderr.writeln('[Asr] session lost; live partial cleared');
      _clearLivePartial(immediate: true);
    }
  }

  Future<void> _asrOpTail = Future<void>.value();

  /// Serializes ASR configuration actions (toggle, save, startup restore) so a
  /// toggle pressed while a save is in flight runs strictly after it and the
  /// final runtime state matches the last user intent.
  Future<T> _enqueueAsrOp<T>(Future<T> Function() op) {
    final previous = _asrOpTail;
    final done = Completer<void>();
    _asrOpTail = done.future;
    return () async {
      await previous;
      try {
        return await op();
      } finally {
        if (!done.isCompleted) done.complete();
      }
    }();
  }

  /// 设置页开关（默认关）。开启前必须探测通过（fail-closed：未配置/不可达时
  /// 开关保持关闭并给出原因）；关闭时停止客户端并清掉实时展示。
  Future<void> setAsrEnabled(bool value) {
    return _enqueueAsrOp(() async {
      final previous = asrEnabled;
      if (previous == value) return;
      try {
        if (value) {
          final availability = await _asr.probe();
          if (!availability.available) {
            notifyListeners();
            return;
          }
          await _asr.setEnabled(true);
          if (_asr.lastEnabledSaveFailed) {
            notifyListeners();
            return;
          }
          asrEnabled = true;
          _asr.start();
        } else {
          await _asr.setEnabled(false);
          if (_asr.lastEnabledSaveFailed) {
            notifyListeners();
            return;
          }
          asrEnabled = false;
          _clearLivePartial(immediate: true);
          await _asr.stop();
        }
        notifyListeners();
      } catch (error) {
        // probe/start/stop 的异常绝不能冒到设置页：回滚并记录。服务侧
        // 自己的兜底会把 health 落到 failed，开关随后置灰。
        asrEnabled = previous;
        if (!previous) _clearLivePartial(immediate: true);
        stderr.writeln(
          '[Asr] toggle $value failed: ${redactAsrSecretText('$error')}',
        );
        notifyListeners();
      }
    });
  }

  /// 启动时读取持久化开关并把「开」落为真实服务：探测失败即回落关闭
  /// （内存态），文件里的 true 保留，下次启动再探测。
  Future<void> _loadAsrEnabled() {
    return _enqueueAsrOp(() async {
      // Local-only load: validates the URL and publishes unavailable/stopped so
      // the settings switch can render without a network probe or process spawn.
      try {
        final settings = await _asr.loadSettings();
        // The startup notify (when `_preferencesReady` flips) can land before
        // this local load finishes; without a notify here the offline
        // transcription entry would never appear until the next state change.
        if (!settings.enabled) {
          notifyListeners();
          return;
        }
        final availability = await _asr.probe();
        if (!availability.available) {
          asrEnabled = false;
          notifyListeners();
          return;
        }
        asrEnabled = true;
        _asr.start();
        notifyListeners();
      } catch (error) {
        asrEnabled = false;
        stderr.writeln(
          '[Asr] startup restore failed: ${redactAsrSecretText('$error')}',
        );
        notifyListeners();
      }
    });
  }

  /// 供设置页加载/重载服务配置（只读本地配置，不联网）。
  Future<AsrSettings> loadAsrSettings() => _asr.loadSettings();

  /// 保存服务配置；Key 只写入 Keychain/内存，绝不进入 settings JSON。
  /// 服务运行中时会用新配置重连。
  Future<AsrSettingsApplyResult> saveAsrSettings(
    AsrSettings settings, {
    String? apiKey,
    bool clearKey = false,
  }) {
    return _enqueueAsrOp(() async {
      final result = await _asr.applySettings(
        settings.copyWith(enabled: asrEnabled),
        apiKey: apiKey,
        clearKey: clearKey,
      );
      if (result.ok &&
          asrEnabled &&
          (!result.settings.enabled || !result.settings.hasBaseUrl)) {
        asrEnabled = false;
        _clearLivePartial(immediate: true);
      }
      notifyListeners();
      return result;
    });
  }

  /// 供设置页显式触发一次服务探测（只探测，不拉起任何进程；fail-closed）。
  Future<void> probeAsrEnvironment() async {
    await _asr.probe();
    notifyListeners();
  }

  /// 供设置页「发送测试音频」实测：按表单现值上传一次 1.5 s 合成音。
  /// 不写配置、不探测、不改 health、不建 take，也不通知 UI（结果由调用方持有）。
  Future<AsrTranscriptionTestResult> testAsrTranscription({
    required String baseUrl,
    required String model,
    required String language,
    required int timeoutMs,
    String? apiKey,
  }) => _asr.testTranscription(
    baseUrl: baseUrl,
    model: model,
    language: language,
    timeoutMs: timeoutMs,
    apiKey: apiKey,
  );

  /// App take 开始（`0x18/82 01` 成功）即开服务会话；发送失败只记日志。
  void _notifyAsrTakeStart(int takeToken) {
    if (!asrEnabled) return;
    _asr.startTake(takeToken);
  }

  /// App take 钉住设备文件后补发 fileId（本地映射；服务端无中途 bind 消息）。
  void _notifyAsrFileBound(int takeToken, int fileId) {
    if (!asrEnabled) return;
    _asr.bindFile(takeToken, fileId);
  }

  /// Pins the App take to the first live file the realtime stream reports.
  ///
  /// Binding only at `done` was too late: when a take's 1A0A was lost, a later
  /// device-key take could be claimed by the stale token (and inherit its
  /// `appStopRequested`). A different live file therefore retires the token
  /// immediately; it must never be re-bound to another take.
  void _bindAppTakeOnRealtimeActive(int fileId) {
    final take = _appTake;
    if (take == null) return;
    final boundId = take.fileId;
    if (boundId == fileId) {
      // A reconnect clears the binding time but leaves the App take pinned to
      // its file. This live edge is the new in-process binding: an inventory
      // requested before it must not supply this take's duration.
      _takeBoundAtElapsed ??= _deleteClock.elapsed;
      return;
    }
    if (boundId != null) {
      _dropAppTake(
        reason: 'App take was bound to $boundId',
        phase: TakePhase.superseded,
        fileId: fileId,
      );
      return;
    }
    // A file this App take cannot have created (pre-start snapshot or an id
    // dated before the App start) is a background/backlog stream. It never
    // consumes the token: the D3200 can resume that stale file *before* its
    // post-start `1A06` names the file this App created, so the token must
    // wait for the announcement instead of retiring on the first background
    // frame. Once a background file was seen, only an announced file may bind
    // (a merely plausible later file could be a device-key take).
    if (_isBackgroundTakeFile(take, fileId)) {
      take.sawBackgroundFile = true;
      stderr.writeln(
        take.announcedFileId != null
            ? '[MicMode] keep App take for announced file '
                  '${take.announcedFileId}: background $fileId'
            : '[MicMode] keep App take: waiting for 1A06 after background '
                  '$fileId',
      );
      return;
    }
    if (!_isBoundTakeFile(take, fileId)) {
      final announced = take.announcedFileId;
      _dropAppTake(
        reason: announced != null
            ? 'not announced App file $announced'
            : take.sawBackgroundFile
            ? 'not announced after background'
            : 'not plausible for App take',
        phase: TakePhase.superseded,
        fileId: fileId,
      );
      return;
    }
    take.fileId = fileId;
    take.fileIdWasPreExisting = take.preExistingAnnouncedIds.contains(fileId);
    _takeBoundAtElapsed ??= _deleteClock.elapsed;
    _claimAsrFileOwner(fileId, take.token);
    stderr.writeln('[MicMode] App take bound to live file $fileId');
    // fileId 在这里钉住后补发给 AsrService（仅本地标注；协议无中途 bind），
    // final 才能按 file 落库。
    _notifyAsrFileBound(take.token, fileId);
  }

  /// Records the file id announced by `1A06` after this App's start.
  ///
  /// Only a plausible file (newer than the start, not in the pre-start
  /// inventory) can become the App take's candidate. A stale resumed file is
  /// never recorded here; it must not consume the token.
  void _recordAnnouncedFileForAppTake(int? fileId, {int? rxSeq}) {
    final take = _appTake;
    if (take == null || fileId == null || fileId <= 0) return;
    // Only the first announcement after `01` may bind. A replayed pre-start
    // 1A06 that was received before the start command is rejected by rxSeq; a
    // fake/test without receive order relies on this being the first call.
    if (take.announcedFileId != null) return;
    if (rxSeq != null && rxSeq <= _takeRxBaseline) return;
    if (!_isAnnouncedTakeCandidate(take, fileId)) return;
    if (take.preStartIds.contains(fileId)) {
      // The id existed before the start. The device may be replaying the old
      // background file or reusing the id; the announcement alone cannot prove
      // which. Record it as pre-existing (never resumable/deletable) but do not
      // consume the one post-start announcement slot: the real new file's 1A06
      // may still follow.
      take.preExistingAnnouncedIds.add(fileId);
      stderr.writeln(
        '[MicMode] post-start 1A06 names pre-start file $fileId; '
        'ownership stays unproven',
      );
      return;
    }
    take.announcedFileId ??= fileId;
    _claimAsrFileOwner(fileId, take.token);
    // The post-start `1A06` is the device's own statement that this is the
    // take's file; an inventory requested before it belongs to the previous
    // take's transport and must not supply this take's duration.
    _takeBoundAtElapsed ??= _deleteClock.elapsed;
  }

  @visibleForTesting
  void handleRecordAnnouncementForTesting(int fileId) =>
      _recordAnnouncedFileForAppTake(fileId);

  /// Whether [fileId] can be pinned to this App take.
  ///
  /// A file named by the post-start `1A06` is accepted by identity even when
  /// its device-clock timestamp is slightly before `startedAt`, because the
  /// D3200 RTC runs behind the Mac (observed ~2 s) and file ids are whole
  /// seconds. After a background resume was seen, only that announcement may
  /// bind: an unannounced later file could belong to a device-key take.
  bool _isBoundTakeFile(_AppTake take, int fileId) {
    if (take.announcedFileId == fileId) return true;
    if (take.sawBackgroundFile) return false;
    return _isPlausibleTakeFile(take, fileId);
  }

  /// Whether [fileId] is an older/background stream rather than this take.
  ///
  /// Covers both the pre-start inventory and files whose device timestamp
  /// predates the App start. The announced file is never background even if
  /// its RTC-derived id looks slightly old.
  bool _isBackgroundTakeFile(_AppTake take, int fileId) {
    if (fileId <= 0) return false;
    if (take.announcedFileId == fileId) return false;
    if (take.preStartIds.contains(fileId)) return true;
    final fileDate = OfflineFileEntry(
      fileId: fileId,
      sizeBytes: 0,
    ).fileIdAsDate;
    if (fileDate == null) return false;
    final startSecond = DateTime.fromMillisecondsSinceEpoch(
      (take.startedAt.millisecondsSinceEpoch ~/ 1000) * 1000,
    );
    return fileDate.isBefore(startSecond);
  }

  /// Admission window for the `1A06` that follows this App's start command.
  ///
  /// The announcement itself proves ownership; this only rejects a clearly
  /// older file that happened to be announced/replayed after the start. The
  /// window covers the measured device RTC lag plus second truncation without
  /// letting a long-finished backlog take claim the new session.
  bool _isAnnouncedTakeCandidate(_AppTake take, int fileId) {
    if (fileId <= 0) return false;
    // A pre-start id is no longer rejected outright: the post-start 1A06 is
    // the device's statement that this id is the current transport. It is
    // accepted only as the first announcement and is flagged
    // `fileIdWasPreExisting`, which drops resume/delete ownership.
    final fileDate = OfflineFileEntry(
      fileId: fileId,
      sizeBytes: 0,
    ).fileIdAsDate;
    if (fileDate == null) return false;
    const deviceClockSkewAllowance = Duration(seconds: 5);
    return !fileDate.isBefore(
      take.startedAt.subtract(deviceClockSkewAllowance),
    );
  }

  /// Whether [fileId] could be the device file this App take created.
  ///
  /// A device `fileId` is a whole-second timestamp while [take.startedAt]
  /// keeps milliseconds, so both are compared at second granularity (a file
  /// created at 12:00:00 belongs to a take started at 12:00:00.900). There is
  /// deliberately no multi-second tolerance: older files are background takes.
  bool _isPlausibleTakeFile(_AppTake take, int fileId) {
    if (fileId <= 0) return false;
    if (take.preStartIds.contains(fileId)) return false;
    final fileDate = OfflineFileEntry(
      fileId: fileId,
      sizeBytes: 0,
    ).fileIdAsDate;
    if (fileDate == null) return false;
    final startSecond = DateTime.fromMillisecondsSinceEpoch(
      (take.startedAt.millisecondsSinceEpoch ~/ 1000) * 1000,
    );
    return !fileDate.isBefore(startSecond);
  }

  /// Retires the in-memory App take and records why.
  ///
  /// A token that still belongs to this take is cleared together with the
  /// resume hint, so a later live start cannot echo a stale identity. When
  /// [clearToken] is false (a normal pause final) the token stays for the
  /// pause→resume path while the journal records `paused`.
  void _dropAppTake({
    required String reason,
    required TakePhase phase,
    int? fileId,
    String? exactPath,
    bool clearToken = true,
  }) {
    final take = _appTake;
    if (take == null) return;
    _appTake = null;
    _appTakeStarted = false;
    _resumeHint = null;
    if (_takeToken == take.token && clearToken) {
      _rememberRetiredPreStartIds(take.token, take: take);
      _takeToken = null;
      _clearAttemptBackgroundSink();
    }
    if (clearToken && _pausedAppTakeMemo?.token == take.token) {
      _pausedAppTakeMemo = null;
    }
    _journalTake(
      token: take.token,
      owner: TakeOwner.app,
      phase: phase,
      fileId: fileId ?? take.fileId,
      startedAt: take.startedAt,
      preStartIds: take.preStartIds,
      exactPath: exactPath,
      fileIdWasPreExisting: take.fileIdWasPreExisting,
      identityUnproven: take.identityUnproven,
    );
    stderr.writeln('[MicMode] drop App take ${take.token}: $reason');
  }

  /// Replaces every `_appTake = null` discard branch.
  void _dropAppTakeForDeviceBoundary({
    required String reason,
    int? fileId,
    bool clearToken = true,
  }) {
    final take = _appTake;
    _pausedAppTakeMemo = null;
    _clearAppDeviceTakeOpenForCurrentDevice();
    if (take == null) return;
    _dropAppTake(
      reason: reason,
      phase: TakePhase.superseded,
      fileId: fileId,
      clearToken: clearToken,
    );
  }

  /// Ends a device/background session token.
  void _finishNonAppToken(int token) {
    if (token >= 0) return;
    _journalTake(
      token: token,
      owner: _ownerForToken(token),
      phase: TakePhase.finalized,
      fileId: _deviceReportedFileId,
      startedAt: _takeIdentity.identityForToken(token)?.startedAt,
    );
    _sessionTokenOwners.remove(token);
    // Retire the attempt's background sink record only when it is *this*
    // token: a newer attempt may already have minted and recorded its own.
    if (_attemptBackgroundSink?.token == token) _clearAttemptBackgroundSink();
    if (_takeToken == token) {
      _rememberRetiredPreStartIds(token);
      _takeToken = null;
    }
  }

  /// Ends whatever session token is current when no `_AppTake` owns it.
  ///
  /// A positive token is a probe-timeout App start: it still becomes a
  /// terminal App identity (resume/delete stay impossible without `_AppTake`).
  /// A device take that starts over an App stop still waiting for its status 0
  /// passes [phase] `superseded`: that stop was never confirmed, so the orphan
  /// did not reach a final proof and must not look like one.
  void _finishOrphanToken(
    int token, {
    TakePhase phase = TakePhase.finalized,
    int? fileId,
  }) {
    if (token < 0) {
      _finishNonAppToken(token);
      return;
    }
    _journalTake(
      token: token,
      owner: TakeOwner.app,
      phase: phase,
      fileId: fileId ?? _deviceReportedFileId,
      startedAt: _takeIdentity.identityForToken(token)?.startedAt,
    );
    _sessionTokenOwners.remove(token);
    if (_takeToken == token) {
      _rememberRetiredPreStartIds(
        token,
        startedAt: _takeIdentity.identityForToken(token)?.startedAt,
      );
      _takeToken = null;
      _clearAttemptBackgroundSink();
    }
  }

  /// Adopts a device take that started while an App stop was still awaiting
  /// its status 0.
  ///
  /// A probe-timeout App start has no `_AppTake`, so the ordinary
  /// `appStopRequested` boundary cannot classify that take. The App stop's
  /// 2 s fallback captured the old token, so this mints the device token and
  /// calls [_resetTakeScopedLatches], which bumps `_stopFallbackGeneration`
  /// and makes that timer a no-op. The App token never had delete ownership on
  /// this path, and the new device token inherits none; the orphan is journaled
  /// as `superseded` and can never create a delete candidate.
  ///
  /// [fileId] is the `1A06` file when that frame arrives first; a `0x18/82`
  /// status 1 carries none, so the cold arm is created for that order.
  /// [startedAt] is the stop request time, the earliest possible start of the
  /// new take; the RTC gate therefore cannot reject a file the new take
  /// created, while the pre-start snapshot rejects the file that just stopped.
  void _adoptDeviceTakeAfterAppStop({
    required int? fileId,
    required DateTime startedAt,
  }) {
    final orphanToken = _takeToken;
    // Snapshot before the orphan is dropped: its file, the App take's
    // pre-start inventory and the current observation all predate this take.
    final preStartIds = _coldPreStartSnapshot();
    if (orphanToken != null) {
      _finishOrphanToken(
        orphanToken,
        phase: TakePhase.superseded,
        fileId: fileId ?? _lastStoppedFileId,
      );
    }
    _clearTransportObservation();
    _takeToken = _mintDeviceToken(
      owner: TakeOwner.device,
      preStartIds: preStartIds,
    );
    final deviceToken = _takeToken!;
    _journalTake(
      token: deviceToken,
      owner: TakeOwner.device,
      phase: TakePhase.starting,
      fileId: fileId,
      startedAt: startedAt,
    );
    // The previous take's pause claim, live-evidence latch, App pause
    // epoch and 2 s stop fallback all end here.
    _resetTakeScopedLatches();
    // `_resetTakeScopedLatches` clears the App-stop wait; the idempotency
    // latch is re-established for the take that now owns the device.
    _stopDeviceTakeToken = deviceToken;
    if (fileId == null) {
      _deviceColdKickArm = _DeviceColdKickArm(
        token: deviceToken,
        owner: TakeOwner.device,
        armedAt: _deleteClock.elapsed,
        takeStartedAt: startedAt,
        preStartIds: preStartIds,
      );
    }
    stderr.writeln(
      '[MicMode] adopt device take after App stop: token $deviceToken '
      'file ${fileId ?? "-"}',
    );
  }

  /// Whether this App take (or a restored one) can own [fileId].
  ///
  /// A restored identity is weaker proof: it needs a paused phase or a device
  /// report of the same file with a compatible transport duration. Otherwise
  /// the caller mints a device/background token and opens fresh.
  bool _appClaimsFile(int? fileId) {
    final take = _appTake;
    if (take != null &&
        !take.appStopRequested &&
        (fileId == null ||
            take.fileId == fileId ||
            take.announcedFileId == fileId ||
            _isBoundTakeFile(take, fileId))) {
      return true;
    }
    final restored = _restoredTake;
    if (restored == null || fileId == null) return false;
    if (_takeToken != restored.token) return false;
    if (restored.fileId != fileId) return false;
    if (!restored.canResume) return false;
    // The advisory duration must have been observed for *this* file in the
    // current transport generation; a value inherited from the previous take
    // (or left in the cache by a late page) is not evidence about this file.
    final currentDuration = _advisoryDurationFor(fileId);
    if (restored.phase == TakePhase.paused) {
      // A restored pause needs current evidence: the device must still report
      // this exact file, and a known duration may not have moved backwards
      // (growth across the pause is expected).
      return _deviceReportsFile(fileId) == true &&
          !_transportDurationMovedBackwards(
            restored.transportDurationMs,
            currentDuration,
          );
    }
    final durationMatches =
        restored.transportDurationMs == null ||
        currentDuration == null ||
        restored.transportDurationMs == currentDuration;
    return _deviceReportsFile(fileId) == true && durationMatches;
  }

  /// A known (`> 0`) transport duration that shrank cannot be the same take.
  ///
  /// `null`/`0` mean "unknown" (a missing list field parses as 0), and a
  /// pause→resume grows the value, which is the normal case.
  static bool _transportDurationMovedBackwards(int? persisted, int? current) {
    if (persisted == null || current == null) return false;
    if (persisted <= 0 || current <= 0) return false;
    return current < persisted;
  }

  /// Device report of the current transport file, or null when unknown.
  ///
  /// Reads only the gated identity file id. A page/status that was rejected
  /// (old transport generation, before the take was bound, or naming a file
  /// this take does not own) leaves this null instead of the raw device id:
  /// it may not veto an explicit resume of the file the take really owns,
  /// while an in-generation report of another file still answers `false`
  /// (fail closed).
  bool? _deviceReportsFile(int fileId) {
    final reported = _identityReportedFileId;
    if (reported == null) return null;
    return reported == fileId;
  }

  /// Advisory duration observed for [fileId] in the current take generation.
  ///
  /// Only a value written together with this file's identity in the current
  /// [_transportReportEpoch] is evidence. A cache left over from another file
  /// or an earlier take returns null (unknown), never a wrong value.
  int? _advisoryDurationFor(int? fileId) {
    if (fileId == null || fileId <= 0) return null;
    if (fileId != _identityReportedFileId) return null;
    if (_currentTransportDurationEpoch != _transportReportEpoch) return null;
    return _currentTransportDuration;
  }

  /// Whether [fileId] can be the device file of the current take.
  ///
  /// Only this take's own bindings count: the App take's bound/announced file,
  /// an explicitly restored identity, or the live sink's current file/token.
  /// The raw [_deviceReportedFileId] is deliberately not proof — it can be
  /// overwritten by a late page from the previous take.
  bool _takeOwnsTransportFile(int? fileId) {
    if (fileId == null || fileId <= 0) return false;
    final take = _appTake;
    if (take != null &&
        !take.appStopRequested &&
        (take.fileId == fileId || take.announcedFileId == fileId)) {
      return true;
    }
    final restored = _restoredTake;
    if (restored != null &&
        _takeToken == restored.token &&
        restored.fileId == fileId) {
      return true;
    }
    // A paused App take keeps its token but loses `_AppTake` (the stream's
    // pause settle drops delete ownership). The journal row for the *current*
    // token is still this take's own identity, so an observation of its file
    // belongs to it. A terminal row never owns anything.
    final token = _takeToken;
    if (token != null) {
      final known = _takeIdentity.identityForToken(token);
      if (known != null && !known.isTerminal && known.fileId == fileId) {
        return true;
      }
    }
    return _takeToken != null &&
        realtimeState.active &&
        realtimeState.fileId == fileId &&
        realtimeState.takeToken == _takeToken;
  }

  /// Records one current-transport observation for the raw device cache and,
  /// when it belongs to this take generation, for the identity/duration pair.
  ///
  /// The raw id is always written (it drives liveness/new-take detection), but
  /// only a generation that started after the take was bound may supply
  /// identity evidence. Duration is additionally limited to a file this take
  /// owns. A list requested for the previous take (its `status0` inventory) is
  /// stamped with the old generation and can therefore never rewrite the new
  /// take's duration; it also cannot veto an explicit resume.
  void _recordTransportObservation({
    required int fileId,
    required int? duration,
    required Duration startedAtElapsed,
    required int transportEpoch,
    required int connectionEpoch,
    required String? deviceId,
  }) {
    if (fileId <= 0) return;
    _deviceReportedFileId = fileId;
    if (transportEpoch != _transportReportEpoch) return;
    if (connectionEpoch != _connectionEpoch) return;
    if (deviceId != _currentDeviceId) return;
    final boundAt = _takeBoundAtElapsed;
    if (boundAt == null || startedAtElapsed < boundAt) return;
    _setIdentityReportedFile(fileId);
    if (!_takeOwnsTransportFile(fileId)) return;
    _currentTransportDuration = duration;
    _currentTransportDurationEpoch = _transportReportEpoch;
  }

  /// Points the gated identity at [fileId], dropping the old duration pair.
  ///
  /// The duration belongs to the file named by [_identityReportedFileId]; when
  /// the identity moves to another file the old observation must not follow
  /// it (the next list refreshes it).
  void _setIdentityReportedFile(int fileId) {
    if (_identityReportedFileId == fileId) return;
    _identityReportedFileId = fileId;
    _currentTransportDuration = null;
    _currentTransportDurationEpoch = null;
  }

  /// Drops the current take's identity/duration observation.
  ///
  /// [advanceEpoch] is for a real take/link boundary: an in-flight inventory
  /// from the previous take must not be able to write its values afterwards.
  /// The cold-start arm is *not* part of this observation: it is take identity
  /// evidence and is cleared only by [_disarmColdKick] at explicit boundaries.
  void _clearTransportObservation({bool advanceEpoch = false}) {
    if (advanceEpoch) _transportReportEpoch++;
    _currentTransportDuration = null;
    _currentTransportDurationEpoch = null;
    _identityReportedFileId = null;
    _takeBoundAtElapsed = null;
  }

  /// Ends the one-shot cold-start inventory arm.
  ///
  /// A status frame or a rejected page must not disarm the only fallback a
  /// cold take has. Only explicit boundaries (status 0, a successful App stop,
  /// a link change, unbind, dispose, an App start or a new device-token mint)
  /// call this.
  void _disarmColdKick() {
    _deviceColdKickArm = null;
  }

  /// File ids that may never be the first live file of the current take.
  ///
  /// The arm is one-shot; [_coldTakePreStartLedger] is its durable per-token
  /// copy and is unioned with every id already known to predate this take.
  /// The snapshot is taken *before* a new file id is recorded for the take, so
  /// a legitimate new file is never excluded (excluding it would block the
  /// only self-rescue path after a failed live start).
  Set<int> _coldPreStartSnapshot({Iterable<int?> extra = const <int?>[]}) {
    // Ids carried from a take that finalized without ever reaching this mint:
    // the per-token ledger below may already be scoped to a token that is
    // gone, so the carry is the only durable copy.
    final ids = <int>{..._lastStoppedPreStartIds};
    final token = _takeToken;
    if (token != null && _coldTakePreStartToken == token) {
      ids.addAll(_coldTakePreStartLedger);
    }
    final arm = _deviceColdKickArm;
    if (arm != null) ids.addAll(arm.preStartIds);
    final take = _appTake;
    if (take != null) {
      ids.addAll(take.preStartIds);
      final takeFileId = take.fileId;
      if (takeFileId != null) ids.add(takeFileId);
      final announced = take.announcedFileId;
      if (announced != null) ids.add(announced);
    }
    void add(int? id) {
      if (id != null && id > 0) ids.add(id);
    }

    add(_currentRecording?.fileId);
    add(_deviceReportedFileId);
    add(_lastStoppedFileId);
    add(_liveStartQueuedFileId);
    add(_liveStartInFlightFileId);
    for (final id in extra) {
      add(id);
    }
    return ids;
  }

  /// Replaces (new token) or unions (same token) the cold pre-start ledger.
  ///
  /// A same-token call never overwrites the ledger with a smaller/empty set:
  /// the arm may already have been consumed, and losing an id would let that
  /// file kick on the next page.
  void _setColdTakePreStartIds(int token, Set<int> ids) {
    if (_coldTakePreStartToken == token) {
      _coldTakePreStartLedger = <int>{..._coldTakePreStartLedger, ...ids};
    } else {
      _coldTakePreStartToken = token;
      _coldTakePreStartLedger = <int>{...ids};
      // Every caller feeds this from a snapshot / App-start set, so the new
      // ledger owns the carried ids; keeping the carry alive would let them
      // outlive the window in which a same-id reuse is still plausible.
      _lastStoppedPreStartIds = const <int>{};
    }
  }

  /// Carries the pre-start ids of a retiring take until the next token's
  /// ledger/arm is established.
  ///
  /// Called immediately *before* a token is cleared (finalize, App start
  /// reset, unproven-App retirement), so the per-token ledger and one-shot arm
  /// are still readable. The take's own files (`take.fileId` /
  /// `take.announcedFileId`) are removed by identity: the next take must be
  /// able to reuse them. Every other id inside the device clock-skew window
  /// before the retired start is kept. There is deliberately no Mac-start
  /// upper bound: the device RTC may lead the Mac's, so a real pre-start id
  /// can be at or after the App start second (ADV④). The `start - skew` lower
  /// bound only drops ids that every later take's RTC gate would reject
  /// anyway; the carry is single-hop and is cleared when the next per-token
  /// ledger is established.
  void _rememberRetiredPreStartIds(
    int? token, {
    _AppTake? take,
    DateTime? startedAt,
    Iterable<int?> extra = const <int?>[],
  }) {
    final ids = <int>{};
    if (token != null) {
      ids.addAll(_coldPreStartIdsFor(token));
      final row = _takeIdentity.identityForToken(token);
      if (row != null) {
        ids.addAll(row.preStartIds);
        startedAt ??= row.startedAt;
      }
    }
    if (take != null) {
      ids.addAll(take.preStartIds);
      startedAt ??= take.startedAt;
    }
    for (final id in extra) {
      if (id != null && id > 0) ids.add(id);
    }
    // The retiring take's own files are the only ids a later take may
    // legitimately reuse in the same device second; remove them by identity.
    // There is no Mac-start upper bound: the device RTC may lead the Mac's,
    // so a real pre-start id can be >= the App start second (ADV④).
    if (take != null) {
      if (take.fileId != null) ids.remove(take.fileId);
      if (take.announcedFileId != null) ids.remove(take.announcedFileId);
    }
    if (ids.isEmpty) return;
    // A token without a journal row (identity store disabled) has no start
    // time; now is a safe substitute for the lower cutoff.
    final started = startedAt ?? _now();
    final cutoffSecond = (started
                .subtract(TakeIdentityPolicy.deviceClockSkewAllowance)
                .millisecondsSinceEpoch) ~/
            1000;
    final carried = <int>{
      for (final id in ids)
        // Lower bound only: an id older than the device clock-skew window
        // fails every later take's RTC gate anyway, and dropping it bounds
        // the carry.
        if (id >= cutoffSecond) id,
    };
    if (carried.isEmpty) return;
    _lastStoppedPreStartIds = <int>{
      ..._lastStoppedPreStartIds,
      ...carried,
    };
  }

  /// Arm/ledger union for [token] (empty when the token owns neither).
  ///
  /// The gate reads this instead of only the arm, so a page delivered after
  /// the one-shot arm was consumed still sees every pre-start id.
  Set<int> _coldPreStartIdsFor(int token) {
    final ids = <int>{};
    if (_coldTakePreStartToken == token) ids.addAll(_coldTakePreStartLedger);
    final arm = _deviceColdKickArm;
    if (arm != null && arm.token == token) ids.addAll(arm.preStartIds);
    return ids;
  }

  /// Whether an inventory generation may start a live session.
  ///
  /// Normal takes keep the original generation gates: the request must belong
  /// to this transport/link/device and must have been issued after the take was
  /// bound. A `status0` or delete-confirmation inventory can name the previous
  /// take's file even after the new take exists and is never allowed to kick.
  /// Device-key cold starts have no binding yet; only the one `autoRealtime`
  /// request armed at the device-token mint may supply the first file, and only
  /// while the take is still file-less and not live. The list trailer must name
  /// a file whose RTC timestamp is compatible with the take start; the
  /// `files.first` fallback is never used on this path.
  bool _fileListRunMayKick(_FileListRun run, OfflineFileList list) {
    if (run.suspect) return false;
    if (run.origin == 'status0' || run.origin.startsWith('deleteConfirm')) {
      return false;
    }
    if (run.transportEpoch != _transportReportEpoch) return false;
    if (run.connectionEpoch != _connectionEpoch) return false;
    if (run.deviceId != _currentDeviceId) return false;
    if (run.requestedToken != _takeToken) return false;

    // Only a sink owned by *this* take may fast-path a page: a sink left
    // active by a replaced take must fall through to the pre-start/arm
    // gates.
    final liveFileId =
        _liveSinkOwnedByCurrentTake ? realtimeState.fileId : null;
    final curr = list.currentTransportTimestamp;
    if (liveFileId != null) {
      // A completed inventory may only target the file the live sink already
      // owns. A late page from the previous take must not supersede it; a
      // genuinely newer file has its own `1A06` path.
      return curr != null && curr > 0 && curr == liveFileId;
    }

    final boundAt = _takeBoundAtElapsed;
    if (boundAt != null) {
      return run.requestedAtElapsed >= boundAt;
    }

    if (run.origin != 'autoRealtime') return false;
    final arm = _deviceColdKickArm;
    if (arm == null) return false;
    if (arm.owner != TakeOwner.device) return false;
    if (arm.token != _takeToken) return false;
    if (_ownerForToken(arm.token) != TakeOwner.device) return false;
    if (_appTake != null) return false;
    if (_liveSinkOwnedByCurrentTake) return false;
    if (run.requestedToken != arm.token) return false;
    if (run.requestedAtElapsed < arm.armedAt) return false;
    if (curr == null || curr <= 0) return false;
    // A file that existed before this take (App pre-start inventory, or the
    // App take this device boundary replaced) is never its first live file,
    // even when its RTC timestamp is still inside the clock-skew tolerance.
    // This is checked before the RTC gate and against the ledger as well: the
    // one-shot arm may already have been consumed by an earlier request.
    if (_coldPreStartIdsFor(arm.token).contains(curr)) return false;
    if (!_fileIdFitsTakeStart(curr, arm.takeStartedAt)) return false;
    final guard = _currentTakeKickGuardId();
    if (guard != null && curr < guard) return false;
    return true;
  }

  /// Lowest file id the current take may still switch to.
  ///
  /// The live sink, an in-flight live-start request, the queued request and
  /// the current token's non-terminal journal row are all evidence that this
  /// take already owns a file. A page naming an older id is therefore a
  /// stale/background page. The queued and in-flight targets are scoped to
  /// the token that requested them: a target from the previous take must not
  /// block a newer take's lower file id.
  int? _currentTakeKickGuardId() {
    int? guard;
    final live = _liveSinkOwnedByCurrentTake ? realtimeState.fileId : null;
    if (live != null && live > 0) guard = live;
    final queued = _liveStartQueuedFileId;
    if (queued != null &&
        queued > 0 &&
        _liveStartQueuedToken == _takeToken &&
        (guard == null || queued > guard)) {
      guard = queued;
    }
    // The queued id is cleared before the drain awaits the start, so the
    // in-flight target is the only guard evidence during the write. It is
    // scoped to the token that requested it: a start still settling from a
    // previous take must not block a newer take's (lower) file id.
    final inFlight = _liveStartInFlightFileId;
    if (inFlight != null &&
        inFlight > 0 &&
        _liveStartInFlightToken == _takeToken &&
        (guard == null || inFlight > guard)) {
      guard = inFlight;
    }
    final token = _takeToken;
    if (token != null) {
      final known = _takeIdentity.identityForToken(token);
      final fileId = known?.fileId;
      if (known != null &&
          !known.isTerminal &&
          fileId != null &&
          fileId > 0 &&
          (guard == null || fileId > guard)) {
        guard = fileId;
      }
    }
    return guard;
  }

  /// Whether a requested inventory page still belongs to the current take.
  ///
  /// Runs are stamped at request enqueue time. A request issued before a new
  /// take/link minted must not overwrite the new take's `lastList` or identity
  /// afterwards. While live, the trailer must name the live file; before live,
  /// an old id below the current-take guard is rejected. Pages that fail this
  /// check are still merged into the inventory but mark the run suspect.
  bool _pageFitsCurrentTake(_FileListRun run, OfflineFileList list) {
    if (run.connectionEpoch != _connectionEpoch) return false;
    if (run.deviceId != _currentDeviceId) return false;
    if (run.transportEpoch != _transportReportEpoch) return false;
    if (run.requestedToken != _takeToken) return false;
    final live = _liveSinkOwnedByCurrentTake ? realtimeState.fileId : null;
    final curr = list.currentTransportTimestamp;
    if (live != null) {
      return curr != null && curr > 0 && curr == live;
    }
    final guard = _currentTakeKickGuardId();
    if (guard != null && curr != null && curr > 0 && curr < guard) {
      return false;
    }
    return true;
  }

  /// Device file ids are whole-second RTC values. A cold-start trailer dated
  /// before the device-token take started (beyond the measured skew) is the
  /// previous take's file, not this one.
  static const int _minDeviceFileIdEpoch = 1000000000;
  static const int _maxDeviceFileIdEpoch = 20000000000;

  static bool _fileIdFitsTakeStart(int fileId, DateTime startedAt) {
    if (fileId <= _minDeviceFileIdEpoch || fileId >= _maxDeviceFileIdEpoch) {
      return false;
    }
    final fileDate = DateTime.fromMillisecondsSinceEpoch(fileId * 1000);
    final startSecond = DateTime.fromMillisecondsSinceEpoch(
      (startedAt.millisecondsSinceEpoch ~/ 1000) * 1000,
    );
    return !fileDate.isBefore(
      startSecond.subtract(TakeIdentityPolicy.deviceClockSkewAllowance),
    );
  }

  /// Whether a generation-less page may name the first file of a cold take.
  ///
  /// A `1A/0E` single page carries no request generation, so
  /// [_fileListRunMayKick] never judges it. For a cold-start device token
  /// (status 1 without a file id) the only safe first file is one whose RTC id
  /// is compatible with the take start and that was not already part of the
  /// pre-start/previous App inventory. Without this gate a background file
  /// would be started and would consume the one-shot cold arm before the real
  /// take's file is known.
  ///
  /// The pre-start set is the arm/ledger union for this token, so a page that
  /// arrives after the arm was consumed by a failed request is still rejected.
  /// A pre-start hit is rejected regardless of its RTC timestamp.
  ///
  /// One exception precedes the live fast path: after an unproven App-take
  /// retirement, a page naming an id carried from that retired take is
  /// rejected even while this attempt's own background sink is live. The live
  /// fast path would otherwise accept the page and open the carried file as a
  /// second sink (P); the sink's own file id is exempt so its refresh page
  /// still reaches the same-file no-op.
  ///
  /// Returns true when the gate does not apply (a live file, an App take or a
  /// bound take already exists), and fail-closed when no take start can be
  /// established.
  bool _coldTakePageMayKick(int fileId) {
    // The record is the only durable carry holder while `_takeToken` is null:
    // [_coldPreStartIdsFor] needs the retired token, which is already gone.
    // The check must precede the live fast path; the attempt's own sink file
    // is exempt so an X refresh page is not pushed into the cold fallthrough.
    final attempt = _attemptBackgroundSink;
    if (attempt != null &&
        _takeToken == null &&
        realtimeState.takeToken == attempt.token &&
        fileId != realtimeState.fileId &&
        attempt.preStartIds.contains(fileId)) {
      return false;
    }
    if (_liveSinkOwnedByCurrentTake) return true;
    if (_appTake != null) return true;
    if (_takeBoundAtElapsed != null) return true;
    final token = _takeToken;
    final arm = _deviceColdKickArm;
    DateTime? startAt;
    Set<int> preStartIds = const <int>{};
    if (arm != null &&
        arm.token == token &&
        arm.owner == TakeOwner.device &&
        _ownerForToken(arm.token) == TakeOwner.device) {
      startAt = arm.takeStartedAt;
      preStartIds = _coldPreStartIdsFor(arm.token);
    } else {
      final known = token == null
          ? null
          : _takeIdentity.identityForToken(token);
      if (known != null && !known.isTerminal) {
        startAt = known.startedAt;
        preStartIds = known.preStartIds;
        // The journal row for a device token deliberately carries no
        // pre-start ids (they must not change `fileWasPreExisting`), so the
        // ledger is the durable copy when the arm was already consumed.
        if (_coldTakePreStartToken == token) {
          preStartIds = <int>{...preStartIds, ..._coldTakePreStartLedger};
        }
      }
    }
    if (startAt == null) return false;
    if (preStartIds.contains(fileId)) return false;
    return _fileIdFitsTakeStart(fileId, startAt);
  }

  /// Whether the published live sink belongs to the take that is current now.
  ///
  /// `realtimeState.active` alone is not proof: a sink opened by a take that
  /// has since been replaced (adopt after an App stop, a new device token)
  /// stays active until it settles. The live fast paths in
  /// [_fileListRunMayKick]/[_coldTakePageMayKick] must fall through to the
  /// pre-start/token gates for such a sink, otherwise a late page naming the
  /// old file would kick/quarantine it and consume the new take's arm.
  ///
  /// Stricter than [_realtimeStateBelongsToCurrentTake] on purpose: a sink
  /// with no token is not live-truth evidence, because that helper's
  /// `_currentRecording` fallback would still accept the replaced sink.
  bool get _liveSinkOwnedByCurrentTake {
    final s = realtimeState;
    final token = s.takeToken;
    if (!s.active || token == null) return false;
    if (token == _takeToken) return true;
    // No newer token may exist for any fallback below: a device/take boundary
    // can leave the old sink (or the old `_AppTake`/background record) in
    // place, and it must not be mistaken for the current take through them.
    if (_takeToken != null) return false;
    // The sink this attempt minted for itself (probe-timeout App start retired
    // by an unproven `1A06`). Negative tokens are monotonic and never reused,
    // and the file id must match exactly, so a half-open/older sink cannot
    // match (ADV⑦).
    final attempt = _attemptBackgroundSink;
    if (attempt != null &&
        token == attempt.token &&
        s.fileId == attempt.fileId) {
      return true;
    }
    final take = _appTake;
    // The `_AppTake` fallback is only valid while no newer token was minted.
    return take != null && token == take.token;
  }

  /// Whether a live stream state belongs to the current take.
  ///
  /// Used only for the pause-claim live-evidence latch: a late byte update
  /// from the previous take must not make a new take look live.
  bool _realtimeStateBelongsToCurrentTake(RealtimeStreamState s) {
    final token = s.takeToken;
    if (token != null) {
      if (token == _takeToken) return true;
      final take = _appTake;
      return take != null && token == take.token;
    }
    final fileId = s.fileId;
    if (fileId == null) return false;
    return fileId == _currentRecording?.fileId;
  }

  /// Whether a fresh open of [fileId] is proven to be a *new* take for that id
  /// (1A06/current transport, this App take, or a restored App token).
  ///
  /// The newest-file fallback list has no current-transport field; without
  /// this proof a fresh open must not retire the previous take's delete state.
  bool _streamFreshReuseIsProven(RealtimeStreamState s, int fileId) {
    final token = s.takeToken;
    if (token == null) return false;
    final take = _appTake;
    if (take != null && token == take.token) return true;
    if (_deviceReportedFileId == fileId) return true;
    if (token == _takeToken && token > 0) return true;
    return false;
  }

  void _handleRealtimeDoneForDeviceDelete(RealtimeStreamState s) {
    final take = _appTake;
    if (take == null) {
      // Device-key start/stop, or a start whose probe timed out: the App never
      // owned this take, so it is never auto-deleted (deliberate R1a choice).
      return;
    }
    // The final must name the same take that the stream opened for this file.
    // A `done` for another take (reused file id, a background stream, or a
    // legacy session with no identity) can never justify deleting this take's
    // device file, and it must not consume the App take token.
    final finalToken = s.takeToken;
    if (finalToken == null || finalToken != take.token) {
      stderr.writeln(
        '[MicMode] keep device file ${s.fileId ?? "-"}: realtime done for '
        'token ${finalToken ?? "-"} (App take ${take.token})',
      );
      return;
    }
    final id = s.fileId;
    final path = s.path;
    final bound =
        id != null &&
        id > 0 &&
        path != null &&
        take.fileId == id &&
        _isBoundTakeFile(take, id);
    if (!bound) {
      if (id != null && _isBackgroundTakeFile(take, id)) {
        // The resumed pre-start file finished (or switched) before the App's
        // own 1A06/file arrived. Keep the token for the announced file.
        stderr.writeln(
          '[MicMode] keep App take after background done $id'
          '${take.announcedFileId == null ? "" : " (announced ${take.announcedFileId})"}',
        );
        return;
      }
      _dropAppTake(
        reason: 'done for an unbound file',
        phase: TakePhase.superseded,
        fileId: id,
      );
      return;
    }
    // 1A0A for the bound App take is definitive proof that the take is over:
    // it also clears a drop-era "may still be open" flag.
    _appTakeStarted = false;
    _clearAppDeviceTakeOpenForCurrentDevice();
    _pausedAppTakeMemo = null;
    _clearDeviceTakeMayBeOpenForCurrentDevice();
    // Persist the terminal identity *before* the candidate exists: the delete
    // gate requires `/finalized + exactPath + token` to agree with the
    // journal immediately before `1A/10`.
    _journalTake(
      token: take.token,
      owner: TakeOwner.app,
      phase: TakePhase.finalized,
      fileId: id,
      startedAt: take.startedAt,
      preStartIds: take.preStartIds,
      exactPath: path,
      fileIdWasPreExisting: take.fileIdWasPreExisting,
      identityUnproven: take.identityUnproven || s.identityUnproven,
    );
    _queueDeviceDeleteCandidate(
      fileId: id,
      opusPath: path,
      bytesReceived: s.bytesReceived,
      sequenceGaps: s.sequenceGaps,
      resumedSession: s.resumedSession,
      integritySuspect: s.integritySuspect,
      identityUnproven: s.identityUnproven,
      appTake: take,
    );
    // One file per App take; the token never outlives its `done` final.
    _dropAppTake(
      reason: '1A0A done',
      phase: TakePhase.finalized,
      fileId: id,
      exactPath: path,
    );
  }

  /// Drops an App take whose realtime stream ended without 1A0A `done`.
  ///
  /// A `switch`/`stop`/`rejected`/`recording_stopped` final can never be
  /// followed by a `done` for the same stream (the stream detaches its file),
  /// so keeping the token would let a *later* device-key take bind to it and
  /// inherit `appStopRequested`. I5/I6 require the opposite: retain the file.
  void _invalidateAppTakeOnUnfinishedFinal(RealtimeStreamState s) {
    final take = _appTake;
    if (take == null) return;
    // While disconnected the token stays with `interrupted = true`, which is
    // the stronger guard for a take whose boundary is unknown.
    if (!connected) return;
    // A final that cannot prove it belongs to this App take must not retire
    // the token: another take may still own the file id (or the stream may
    // have no identity at all). The token is dropped only by a final that is
    // explicitly attributed to it.
    final finalToken = s.takeToken;
    if (finalToken == null || finalToken != take.token) {
      stderr.writeln(
        '[MicMode] keep App take after final ${s.finalizeReason}: stream token '
        '${finalToken ?? "-"} is not App take ${take.token}',
      );
      return;
    }
    final id = s.fileId;
    // A final for a background/backlog stream (pre-start resume, or an older
    // file the device replayed before its 1A06) does not end this take.
    if (id != null && _isBackgroundTakeFile(take, id)) {
      stderr.writeln(
        '[MicMode] keep App take after background final $id '
        '(${s.finalizeReason})',
      );
      return;
    }
    _appTakeStarted = false;
    // A pause final still belongs to the same take and may be resumed. The
    // stream reports `recording_paused` for a device-confirmed pause settle
    // and keeps the historical `recording_stopped` for generic settles (older
    // callers/takeover recovery); an App take accepts both as a pause. Any
    // other unfinished final is a hard boundary. Both drop the delete
    // ownership (a paused/failed take is never deletable), but the journal
    // distinguishes them so a real pause can still append.
    final pauseFinal =
        s.finalizeReason == 'recording_stopped' ||
        s.finalizeReason == 'recording_paused';
    if (pauseFinal) {
      if (take.fileId == null && id != null && id > 0) take.fileId = id;
      if (take.announcedFileId == null && take.fileId != null) {
        take.announcedFileId = take.fileId;
      }
      _pausedAppTakeMemo = take;
    } else {
      _pausedAppTakeMemo = null;
    }
    _dropAppTake(
      reason: 'take ended without 1A0A (${s.finalizeReason})',
      phase: pauseFinal ? TakePhase.paused : TakePhase.superseded,
      fileId: id,
      exactPath: s.path,
      clearToken: !pauseFinal,
    );
    stderr.writeln(
      '[MicMode] keep device file ${id ?? "-"}: take ended without 1A0A '
      '(${s.finalizeReason})',
    );
  }

  /// The one and only place a device-delete candidate can be created.
  ///
  /// Everything here has already been bound to an App take; the policy decides
  /// whether the candidate is kept (`hold`) or rejected (`drop`).
  void _queueDeviceDeleteCandidate({
    required int fileId,
    required String opusPath,
    required int bytesReceived,
    required int sequenceGaps,
    required bool resumedSession,
    required bool integritySuspect,
    required bool identityUnproven,
    required _AppTake appTake,
  }) {
    // The candidate must delete the device file whose bytes the local copy
    // mirrors. A path that names another recording (or no recording id) is not
    // proof of a local copy for [fileId], so the device file is kept.
    if (ExportCatalog.fileIdFromPath(opusPath) != fileId) {
      stderr.writeln(
        '[MicMode] keep device file $fileId: local path '
        '${p.basename(opusPath)} does not name that file',
      );
      return;
    }
    final deviceId = _currentDeviceId;
    final finalizedAt = _deleteClock.elapsed;
    var opusExists = false;
    var opusLength = -1;
    try {
      final file = File(opusPath);
      opusExists = file.existsSync();
      if (opusExists) opusLength = file.lengthSync();
    } catch (_) {}
    final facts = DeviceDeleteFacts(
      autoDeleteEnabled: autoDeleteDeviceRecordings,
      hasAppTake: true,
      appStopRequested: appTake.appStopRequested,
      takePaused: appTake.paused,
      takeInterrupted: appTake.interrupted,
      takeFileId: appTake.fileId,
      finalFileId: fileId,
      bytesReceived: bytesReceived,
      sequenceGaps: sequenceGaps,
      resumedSession: resumedSession,
      integritySuspect: integritySuspect,
      opusExists: opusExists,
      opusLength: opusLength,
      devicePayloadBytes: _devicePayloadBytesFor(fileId),
      currentlyRecording: recording || recordingPaused,
      realtimeActive: realtimeState.active,
      fileIdWasPreExisting: appTake.fileIdWasPreExisting,
      identityUnproven: appTake.identityUnproven || identityUnproven,
    );
    if (!_deletePolicy.shouldEnqueue(facts)) {
      stderr.writeln('[MicMode] keep device file $fileId: failed pre-check');
      _recordDeviceDeleteStatus(
        fileId: fileId,
        stage: DeviceDeleteStage.kept,
        reason: _keptReasonForFacts(facts),
        localCopyConfirmed: _factsLocalCopyConfirmed(facts),
        deviceId: deviceId,
        facts: facts,
        finalizedAtElapsed: finalizedAt,
        takeToken: appTake.token,
        exactPath: opusPath,
      );
      return;
    }
    final candidate = _DeleteCandidate(
      deviceId: deviceId,
      fileId: fileId,
      opusPath: opusPath,
      exactPath: opusPath,
      takeToken: appTake.token,
      bytesReceived: bytesReceived,
      sequenceGaps: sequenceGaps,
      resumedSession: resumedSession,
      integritySuspect: integritySuspect,
      identityUnproven: appTake.identityUnproven || identityUnproven,
      fileIdWasPreExisting: appTake.fileIdWasPreExisting,
      finalizedAtElapsed: finalizedAt,
    );
    final existing = _pendingDeviceDeletes.putIfAbsent(fileId, () => candidate);
    if (identical(existing, candidate)) _deviceDeleteRetryAttempts = 0;
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.pending,
      reason: _pendingReasonForFacts(facts),
      localCopyConfirmed: _factsLocalCopyConfirmed(facts),
      deviceId: deviceId,
      facts: facts,
      finalizedAtElapsed: candidate.finalizedAtElapsed,
      takeToken: candidate.takeToken,
      exactPath: candidate.exactPath,
    );
    unawaited(_persistSettings());
    // `realtimeState` is assigned after this callback, so leave a settle beat
    // before the flush reads it; otherwise the old active stream would hold.
    _scheduleDeviceDeleteFlush();
  }

  int? _devicePayloadBytesFor(int fileId) {
    for (final entry in files) {
      if (entry.fileId == fileId) return entry.payloadBytes;
    }
    return null;
  }

  /// The policy's local-completeness verdict, computed from the same facts
  /// ([DeviceDeletePolicy.decide]'s local gate) and never from
  /// [hasLocalExportCopy].
  bool _factsLocalCopyConfirmed(DeviceDeleteFacts facts) =>
      facts.bytesReceived > 0 &&
      facts.sequenceGaps == 0 &&
      !facts.resumedSession &&
      !facts.integritySuspect &&
      facts.opusExists &&
      facts.opusLength == facts.bytesReceived;

  /// A candidate only exists after the local gate passed, so its stored facts
  /// are the whole verdict; the file is not re-read for a display-only status.
  bool _candidateLocalCopyConfirmed(_DeleteCandidate candidate) =>
      candidate.bytesReceived > 0 &&
      candidate.sequenceGaps == 0 &&
      !candidate.resumedSession &&
      !candidate.integritySuspect;

  /// Re-checks the journal immediately before `1A/10`.
  ///
  /// The candidate must still be the *same* finalized App take, pointing at the
  /// exact same local path, on the same device. A missing/other/failed entry
  /// retires the candidate fail closed. When persistence is disabled (tests),
  /// there is no journal to consult and the in-memory candidate is the proof.
  bool _candidateIdentityStillValid(_DeleteCandidate candidate) {
    if (!_takeIdentity.enabled) return true;
    if (_takeIdentity.loadFailed) return false;
    if (candidate.takeToken <= 0) return false;
    if (candidate.fileIdWasPreExisting || candidate.identityUnproven) {
      return false;
    }
    if (_takeIdentity.hasUnpersistedToken(candidate.takeToken)) return false;
    final identity = _takeIdentity.identityForFile(candidate.fileId);
    if (identity == null) return false;
    if (identity.owner != TakeOwner.app) return false;
    if (identity.token != candidate.takeToken) return false;
    if (identity.phase != TakePhase.finalized) return false;
    if (identity.fileIdWasPreExisting || identity.identityUnproven) {
      return false;
    }
    if (identity.deviceSerial != candidate.deviceId) return false;
    final exactPath = identity.exactPath;
    if (exactPath == null) return false;
    return p.equals(p.absolute(exactPath), p.absolute(candidate.exactPath));
  }

  /// Why a `drop` happened, in the policy's own gate order.
  DeviceDeleteReason _keptReasonForFacts(DeviceDeleteFacts facts) {
    if (!facts.autoDeleteEnabled) return DeviceDeleteReason.autoDeleteDisabled;
    if (facts.takePaused) return DeviceDeleteReason.pausedTake;
    if (facts.takeInterrupted) return DeviceDeleteReason.interruptedTake;
    if (facts.fileIdWasPreExisting) return DeviceDeleteReason.fileIdReused;
    if (facts.identityUnproven) return DeviceDeleteReason.interruptedTake;
    if (!facts.hasAppTake || !facts.appStopRequested) {
      return DeviceDeleteReason.deviceKeyTake;
    }
    final takeFileId = facts.takeFileId;
    final finalFileId = facts.finalFileId;
    if (takeFileId == null ||
        finalFileId == null ||
        takeFileId <= 0 ||
        finalFileId <= 0 ||
        takeFileId != finalFileId) {
      return DeviceDeleteReason.fileIdReused;
    }
    if (!_factsLocalCopyConfirmed(facts)) {
      return DeviceDeleteReason.localIncomplete;
    }
    return DeviceDeleteReason.manifestMismatch;
  }

  /// Why a `hold` happened: a busy device or an inventory that has not listed
  /// the file yet.
  DeviceDeleteReason _pendingReasonForFacts(DeviceDeleteFacts facts) =>
      facts.currentlyRecording || facts.realtimeActive
      ? DeviceDeleteReason.deviceBusy
      : DeviceDeleteReason.manifestPending;

  /// Records one decision snapshot, at most once per change.
  ///
  /// Display-only: callers must already have made the decision. [deviceId]
  /// defaults to the current recorder so a late write for a device being left
  /// behind cannot attach its status to the next device.
  bool _sameDeviceDeleteFacts(DeviceDeleteFacts a, DeviceDeleteFacts b) =>
      a.autoDeleteEnabled == b.autoDeleteEnabled &&
      a.hasAppTake == b.hasAppTake &&
      a.appStopRequested == b.appStopRequested &&
      a.takePaused == b.takePaused &&
      a.takeInterrupted == b.takeInterrupted &&
      a.takeFileId == b.takeFileId &&
      a.finalFileId == b.finalFileId &&
      a.bytesReceived == b.bytesReceived &&
      a.sequenceGaps == b.sequenceGaps &&
      a.resumedSession == b.resumedSession &&
      a.integritySuspect == b.integritySuspect &&
      a.opusExists == b.opusExists &&
      a.opusLength == b.opusLength &&
      a.devicePayloadBytes == b.devicePayloadBytes &&
      a.currentlyRecording == b.currentlyRecording &&
      a.realtimeActive == b.realtimeActive &&
      a.fileIdWasPreExisting == b.fileIdWasPreExisting &&
      a.identityUnproven == b.identityUnproven;

  bool _sameDeviceDeleteSnapshot(
    _DeviceDeleteStatusEntry entry,
    DeviceDeleteFacts? facts,
    Duration? finalizedAtElapsed,
    int? takeToken,
    String? exactPath,
  ) {
    if (facts == null &&
        finalizedAtElapsed == null &&
        takeToken == null &&
        exactPath == null) {
      return entry.facts == null &&
          entry.finalizedAtElapsed == null &&
          entry.takeToken == null &&
          entry.exactPath == null;
    }
    return entry.facts != null &&
        _sameDeviceDeleteFacts(entry.facts!, facts!) &&
        entry.finalizedAtElapsed == finalizedAtElapsed &&
        entry.takeToken == takeToken &&
        entry.exactPath == exactPath;
  }

  void _recordDeviceDeleteStatus({
    required int fileId,
    required DeviceDeleteStage stage,
    required DeviceDeleteReason reason,
    required bool localCopyConfirmed,
    String? deviceId,
    bool notify = true,
    DeviceDeleteFacts? facts,
    Duration? finalizedAtElapsed,
    int? takeToken,
    String? exactPath,
  }) {
    if (_disposed) return;
    final owner = deviceId ?? _currentDeviceId;
    // The snapshot is only meaningful as a whole; a partial record is stored
    // without one so recheck sees it as display-only.
    final hasSnapshot =
        facts != null &&
        finalizedAtElapsed != null &&
        takeToken != null &&
        exactPath != null;
    final snapFacts = hasSnapshot ? facts : null;
    final snapAt = hasSnapshot ? finalizedAtElapsed : null;
    final snapToken = hasSnapshot ? takeToken : null;
    final snapPath = hasSnapshot ? exactPath : null;
    final existing = _deviceDeleteStatuses[fileId];
    final samePublic =
        existing != null &&
        existing.deviceId == owner &&
        existing.status.stage == stage &&
        existing.status.reason == reason &&
        existing.status.localCopyConfirmed == localCopyConfirmed;
    if (samePublic) {
      if (_sameDeviceDeleteSnapshot(
        existing,
        snapFacts,
        snapAt,
        snapToken,
        snapPath,
      )) {
        return;
      }
      // Same visible decision: swap the snapshot only, without a rebuild.
      _deviceDeleteStatuses[fileId] = _DeviceDeleteStatusEntry(
        deviceId: owner,
        status: existing.status,
        facts: snapFacts,
        finalizedAtElapsed: snapAt,
        takeToken: snapToken,
        exactPath: snapPath,
      );
      return;
    }
    _deviceDeleteStatuses[fileId] = _DeviceDeleteStatusEntry(
      deviceId: owner,
      status: DeviceDeleteStatus(
        stage: stage,
        reason: reason,
        localCopyConfirmed: localCopyConfirmed,
      ),
      facts: snapFacts,
      finalizedAtElapsed: snapAt,
      takeToken: snapToken,
      exactPath: snapPath,
    );
    while (_deviceDeleteStatuses.length > _deviceDeleteStatusMaxEntries) {
      _deviceDeleteStatuses.remove(_deviceDeleteStatuses.keys.first);
    }
    if (notify) notifyListeners();
  }

  /// Drops every status record. Used when the decision scope itself ends
  /// (setting off, another recorder) — callers notify.
  void _clearDeviceDeleteStatuses() {
    _deviceDeleteStatuses.clear();
  }

  /// A previously recorded completeness verdict for the same recorder, used
  /// when a manual delete confirms a file that also had an auto intent.
  bool _storedLocalCopyConfirmed(int fileId) {
    final entry = _deviceDeleteStatuses[fileId];
    if (entry == null || entry.deviceId != _currentDeviceId) return false;
    return entry.status.localCopyConfirmed;
  }

  String? transcriptForPath(String path) {
    final raw = _rawTranscriptForPath(path);
    if (raw == null) return null;
    return applyTranscriptSpeakerAliases(
      normalizeSttText(raw),
      _speakerAliasesForPath(path),
    );
  }

  String? _rawTranscriptForPath(String path) {
    final direct = transcriptsByPath[path];
    if (direct != null && direct.isNotEmpty) return direct;
    final id = fileIdFromPath(path);
    if (id != null) {
      final byId = transcriptsByFileId[id];
      if (byId != null && byId.isNotEmpty) return byId;
    }
    return null;
  }

  String? transcriptForFileId(int fileId) {
    final raw = transcriptsByFileId[fileId];
    if (raw == null) return null;
    return applyTranscriptSpeakerAliases(
      normalizeSttText(raw),
      speakerAliasesByFileId[fileId] ?? const {},
    );
  }

  List<TranscriptSpeaker> transcriptSpeakersForPath(String path) {
    final raw = _rawTranscriptForPath(path);
    if (raw == null) return const [];
    return extractTranscriptSpeakers(
      normalizeSttText(raw),
      aliases: _speakerAliasesForPath(path),
    );
  }

  Future<void> renameTranscriptSpeaker(
    String path,
    String speakerId,
    String value,
  ) async {
    final id = speakerId.trim();
    final raw = _rawTranscriptForPath(path);
    if (id.isEmpty ||
        raw == null ||
        !extractTranscriptSpeakers(normalizeSttText(raw))
            .any((speaker) => speaker.id == id)) {
      throw ArgumentError('说话人不存在');
    }

    var alias = value.trim();
    alias = alias.replaceFirst(RegExp(r'[:：]\s*$'), '').trimRight();
    if (alias.isEmpty) throw ArgumentError('请输入说话人姓名');
    if (alias.runes.length > 40) throw ArgumentError('说话人姓名不能超过 40 个字符');

    final defaultLabel = '说话人 $id';
    final fileId = fileIdFromPath(path);
    if (alias == defaultLabel && _transcriptsLoadPending) {
      _transcriptDeletedAliasSpeakersByPath
          .putIfAbsent(path, () => <String>{})
          .add(id);
      if (fileId != null) {
        _transcriptDeletedAliasSpeakersByFileId
            .putIfAbsent(fileId, () => <String>{})
            .add(id);
      }
    }
    _setSpeakerAlias(speakerAliasesByPath, path, id, alias, defaultLabel);
    if (fileId != null) {
      _setSpeakerAlias(speakerAliasesByFileId, fileId, id, alias, defaultLabel);
    }
    notifyListeners();
    await _persistTranscripts();
  }

  Map<String, String> _speakerAliasesForPath(String path) {
    final direct = speakerAliasesByPath[path];
    if (direct != null) return direct;
    final id = fileIdFromPath(path);
    return id == null ? const {} : speakerAliasesByFileId[id] ?? const {};
  }

  void _setSpeakerAlias<K>(
    Map<K, Map<String, String>> aliasesByRecording,
    K recording,
    String speakerId,
    String alias,
    String defaultLabel,
  ) {
    if (alias == defaultLabel) {
      final aliases = aliasesByRecording[recording];
      aliases?.remove(speakerId);
      if (aliases?.isEmpty ?? false) aliasesByRecording.remove(recording);
      return;
    }
    aliasesByRecording.putIfAbsent(
      recording,
      () => <String, String>{},
    )[speakerId] = alias;
  }

  /// Live BLE Opus frame → PCM16 → level meter and/or local PCM tap.
  ///
  /// The 48 kHz PCM is decoded once and fanned out: the narrow live level
  /// (`liveInputLevel`, the device's **pre-DSP** input) and the BlackHole tap.
  /// A frame is only decoded when one of them wants it, so a take with no
  /// visible meter and no self-test costs no decode work.
  void _onRealtimeOpusFrame(Uint8List frame) {
    final tapEnabled = _pcmTap.enabled;
    final levelWanted = _liveLevelMeter.hasObservers || _selfTest.needsLevel;
    if (!tapEnabled && !levelWanted) return;
    if (tapEnabled) {
      _tapCalls++;
      if (_tapCalls % 100 == 1) {
        stderr.writeln(
          '[TapStat] calls=$_tapCalls ok=${_pcmTapDecoder.framesDecoded} '
          'fail=${_pcmTapDecoder.framesFailed} clients=${_pcmTap.clientCount} '
          'tap=${identityHashCode(_pcmTap)}',
        );
      }
    }
    if (_pcmTapDecoder.ensureStarted()) {
      final pcm = _pcmTapDecoder.decodeFrame(frame);
      if (pcm != null && pcm.isNotEmpty) {
        if (levelWanted) _liveLevelMeter.addPcm16(pcm);
        if (tapEnabled) _pcmTap.write(pcm);
      }
    }
  }

  @visibleForTesting
  void handleRealtimeOpusFrameForTesting(Uint8List frame) =>
      _onRealtimeOpusFrame(frame);

  /// Feeds decoded PCM16 straight into the narrow level signal.
  ///
  /// Host tests have no libopus (`ensureStarted` fails), so the controller
  /// level/self-test tests use this seam instead of the realtime decoder. It
  /// never notifies the controller.
  @visibleForTesting
  void handleRealtimePcmForTesting(Uint8List pcm) {
    if (pcm.isEmpty) return;
    _liveLevelMeter.addPcm16(pcm);
  }

  @visibleForTesting
  void handleRealtimeStateForTesting(RealtimeStreamState state) =>
      _onRealtimeState(state);

  void setAutoRealtime(bool v) {
    final wasEnabled = autoRealtime;
    autoRealtime = v;
    // Turning automatic transfer off must not abandon a finalize-tail claim.
    // A cancelled normal pass may have stopped before producing the exact
    // copy, so ask for one claim-only pass after it unwinds. Scheduling now
    // would be a no-op while `_autoTransferRunning` is still true.
    if (!v && wasEnabled) {
      if (_autoTransferRunning) {
        _blePull.cancel();
        _autoTransferRestartForClaims = true;
      } else if (_offlineDeleteClaims.isNotEmpty) {
        _scheduleAutoTransferMissing();
      }
    }
    notifyListeners();
    unawaited(_persistSettings());
    if (v && connected) {
      if (recording || info?.recording == true) {
        unawaited(_maybeStartAutoRealtime(reason: 'setting_enabled'));
      } else {
        unawaited(refreshFilesOnTabEnter());
      }
    }
  }

  void setAudioProfile(AudioProfile profile) {
    if (audioProfile == profile) return;
    audioProfile = profile;
    notifyListeners();
    unawaited(_applyAudioProfile(persist: true));
  }

  void setAutoDeleteDeviceRecordings(bool value) {
    if (autoDeleteDeviceRecordings == value) return;
    autoDeleteDeviceRecordings = value;
    _deviceDeleteRetryAttempts = 0;
    if (!value) {
      // Opting out also cancels deletions that were queued but not yet sent,
      // otherwise re-enabling the switch later would delete old sessions.
      _pendingDeviceDeletes.clear();
      _offlineDeleteClaims.clear();
      // The decision scope ends here: a stale “待删除/已删除” must not survive
      // a setting flip (the recorded reasons would no longer be actionable).
      _clearDeviceDeleteStatuses();
      // A claim-only pull exists solely to finish a delete; with the setting
      // off it must not keep downloading. A normal auto transfer the user
      // explicitly enabled is left alone.
      if (!autoRealtime && _autoTransferRunning) _blePull.cancel();
      _deviceDeleteDirty = false;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteFlushTimer?.cancel();
    }
    notifyListeners();
    unawaited(_persistSettings());
    if (value) unawaited(_flushPendingDeviceDeletes());
  }

  /// Turns automatic `.opus → .wav` generation on or off and persists it.
  ///
  /// Never back-fills history: only recordings finalized after the change are
  /// affected, and turning it off deletes no existing `.wav`.
  void setAutoGenerateWav(bool value) {
    if (autoGenerateWav == value) return;
    autoGenerateWav = value;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// Whether the one-time disclosure for the existing 「用完删除设备录音」
  /// setting should be visible.
  ///
  /// Requires a completed settings load, so a save from the menu bar or a
  /// `loadPersistedState:false` test/preview can never mark an unseen notice
  /// as seen. With auto-delete off the notice stays hidden; turning the switch
  /// back on re-exposes it until the user dismisses it.
  bool get shouldShowAutoDeleteNotice =>
      _autoDeleteNoticeSeenLoaded &&
      autoDeleteDeviceRecordings &&
      !_autoDeleteNoticeSeen;

  /// Dismisses the one-time notice and persists that fact.
  ///
  /// This writes only the disclosure flag: the delete policy inputs, pending
  /// delete candidates, device-delete statuses and the auto-delete switch are
  /// untouched. The guard makes a duplicate tap, an already-dismissed card or
  /// an acknowledgement while auto-delete is off a no-op.
  void acknowledgeAutoDeleteNotice() {
    if (!shouldShowAutoDeleteNotice) return;
    _autoDeleteNoticeSeen = true;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// Re-reads the macOS login-item status.
  ///
  /// This is the only call made on mount/load: it never registers or
  /// unregisters, so opening the settings page cannot change the user's login
  /// items.
  Future<void> refreshLoginItemStatus() async {
    if (_disposed || _loginItemBusy) return;
    _loginItemBusy = true;
    notifyListeners();
    LoginItemState state;
    try {
      state = await _loginItemService.readStatus();
    } catch (error) {
      state = LoginItemState(
        status: LoginItemStatus.error,
        detail: '读取登录项状态失败：$error',
      );
    }
    if (_disposed) return;
    _loginItemState = state;
    _loginItemBusy = false;
    notifyListeners();
  }

  /// Registers or unregisters the app as a login item.
  ///
  /// The request is only a trigger; the switch is always driven by a fresh
  /// system status read afterwards. A permission/approval state or an error is
  /// reported as a failure message, never as a successful toggle.
  Future<SettingsApplyResult> setLaunchAtLogin(bool enabled) async {
    if (_disposed) return const SettingsApplyResult.failure('App 正在退出');
    if (_loginItemBusy) {
      return const SettingsApplyResult.failure('正在处理登录项状态，请稍候');
    }
    final current = _loginItemState;
    if (current == null) {
      return const SettingsApplyResult.failure('尚未读取登录项状态，请稍后重试');
    }
    if (current.status == LoginItemStatus.unsupported ||
        current.status == LoginItemStatus.error) {
      return SettingsApplyResult.failure(
        current.detail ??
            (current.status == LoginItemStatus.unsupported
                ? '当前环境不支持自动设置登录项'
                : '登录项状态异常，请重试'),
      );
    }

    _loginItemBusy = true;
    notifyListeners();
    LoginItemState? requested;
    Object? requestError;
    try {
      requested = await _loginItemService.setEnabled(enabled);
    } catch (error) {
      requestError = error;
    }
    // A register/unregister can be idempotent (`alreadyRegistered` /
    // `jobNotFound`) or end at requiresApproval. Only the system status is
    // shown as the result, so re-read it even when the request itself failed.
    LoginItemState next;
    try {
      next = await _loginItemService.readStatus();
    } catch (error) {
      next =
          requested ??
          LoginItemState(
            status: LoginItemStatus.error,
            detail: '登录项操作失败：${requestError ?? error}',
          );
    }
    if (_disposed) return const SettingsApplyResult.failure('App 正在退出');

    _loginItemState = next;
    _loginItemBusy = false;
    notifyListeners();

    final detail =
        next.detail ??
        (requested?.status == LoginItemStatus.error ? requested?.detail : null) ??
        (requestError == null ? null : '登录项操作失败：$requestError');
    if (next.status == LoginItemStatus.unsupported) {
      return SettingsApplyResult.failure(
        detail ?? '当前环境不支持自动设置登录项',
      );
    }
    if (next.status == LoginItemStatus.error) {
      return SettingsApplyResult.failure(detail ?? '登录项设置失败');
    }
    if (next.isEnabled == enabled) {
      return SettingsApplyResult.success(
        enabled ? '已开启登录时自动启动' : '已关闭登录时自动启动',
      );
    }
    return SettingsApplyResult.failure(
      detail ??
          (enabled
              ? '登录项未生效；请在「系统设置 → 通用 → 登录项」中允许本 App。'
              : '登录项仍处于开启状态；请在「系统设置 → 通用 → 登录项」中关闭。'),
    );
  }

  /// Opens System Settings → General → Login Items. Returns whether the
  /// request was handed to the system.
  Future<bool> openLoginItemsSettings() async {
    try {
      return await _loginItemService.openSystemSettings();
    } catch (error) {
      debugPrint('[LoginItem] open settings failed: $error');
      return false;
    }
  }

  /// Persists a silent-start change before reporting success. A failed write
  /// rolls the in-memory value back, so the switch never shows an unapplied
  /// preference. Native receives the value afterwards to cache it for the next
  /// launch.
  Future<SettingsApplyResult> setSilentStart(bool value) async {
    if (_silentStart == value) return const SettingsApplyResult.success();
    try {
      await _settingsLoaded;
    } catch (_) {
      // Loading already fell back to documented defaults; a later save may
      // still succeed.
    }
    if (_disposed) return const SettingsApplyResult.failure('App 正在退出');

    final previous = _silentStart;
    _silentStart = value;
    notifyListeners();
    try {
      await _persistSettings(strict: true);
    } catch (error) {
      _silentStart = previous;
      notifyListeners();
      return SettingsApplyResult.failure('保存失败：$error');
    }
    unawaited(_applyWindowPreferences(initial: false));
    return const SettingsApplyResult.success();
  }

  /// Persists a close-behaviour change with the same rollback contract as
  /// [setSilentStart]. The native side caches it and uses it on the next close.
  Future<SettingsApplyResult> setHideOnClose(bool value) async {
    if (_hideOnClose == value) return const SettingsApplyResult.success();
    try {
      await _settingsLoaded;
    } catch (_) {
      // See setSilentStart.
    }
    if (_disposed) return const SettingsApplyResult.failure('App 正在退出');

    final previous = _hideOnClose;
    _hideOnClose = value;
    notifyListeners();
    try {
      await _persistSettings(strict: true);
    } catch (error) {
      _hideOnClose = previous;
      notifyListeners();
      return SettingsApplyResult.failure('保存失败：$error');
    }
    unawaited(_applyWindowPreferences(initial: false));
    return const SettingsApplyResult.success();
  }

  Future<void> _applyWindowPreferences({required bool initial}) async {
    try {
      await _windowPreferencesService.apply(
        silentStart: _silentStart,
        hideOnClose: _hideOnClose,
        initial: initial,
      );
    } catch (error) {
      // The window preference is best effort; a missing native channel must
      // not fail the settings save or recording path.
      debugPrint('[WindowPreferences] apply failed: $error');
    }
  }

  Future<void> _applyAudioProfile({bool persist = false}) async {
    final sink = audioProfileSink;
    if (sink != null) {
      await sink(audioProfile);
    } else {
      await BridgeService.instance.setProfile(audioProfile);
    }
    await _syncAudioProfileMenu();
    if (persist) await _persistSettings();
  }

  Future<void> _syncAudioProfileMenu() async {
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await const MethodChannel('soundcore/menubar')
          .invokeMethod('updateAudioProfileMenu', audioProfile.id);
    } catch (error) {
      debugPrint('[AudioProfile] menu sync failed: $error');
    }
  }

  /// Background stream finalization can outlive a recorder disconnect after a
  /// long take; it must not keep the live page open once the device is gone.
  bool get isLiveSession => connected && (recording || realtimeState.active);

  /// Starts the live-session marker for the take that just began. Historical
  /// transcripts are read-only, so a session only tracks path/pause/finalize.
  void _beginNewLiveSession() {
    final previous = _currentRecording;
    if (previous != null) previous.finalizing = false;
    // A new take invalidates every ownership token that was scoped to the
    // previous one: the status-2 pause claim, the App's own pause marker, the
    // live-evidence latch and the 2 s stop fallback.
    _resetTakeScopedLatches();
    _sampleTakeBaseline();
    _currentSessionId =
        '${DateTime.now().microsecondsSinceEpoch}-${++liveSessionRevision}';
    _recordingSessions[_currentSessionId!] = _RecordingSession(
      _currentSessionId!,
    );
    notifyListeners();
  }

  /// Ends every latch/timer that was scoped to the previous take.
  ///
  /// A device-boundary token mint (a device-key start, or a device take that
  /// starts while the App's stop is still awaiting its status 0) is a new take
  /// even though it does not open a `_RecordingSession` through
  /// [_beginNewLiveSession]. Without this reset the previous take's confirmed
  /// pause epoch, live-evidence latch and 2 s App-stop fallback could authorize
  /// or end the new take.
  void _resetTakeScopedLatches() {
    _takeEpoch++;
    _takeLiveEvidenceEpoch = -1;
    _appPauseEpoch = -1;
    _takeStatusNamedToken = null;
    _takeStatusNamedFileId = null;
    _cancelPauseClaim();
    _stopFallbackGeneration++;
    // An App stop belongs to the take this reset ends: the next take owns the
    // device now, so its later status 0 must not be attributed to that stop.
    _clearAppStopWait();
    // A new take also ends the previous attempt's own background sink record.
    _clearAttemptBackgroundSink();
    // A take boundary is a level boundary: the hero must not keep showing the
    // previous take's window. The self-test treats a *different* take's
    // boundary as an interruption; its own boundary arrives before its token
    // is injected and is ignored there.
    _selfTest.onTakeBoundary(_takeToken);
    _liveLevelMeter.reset();
    _liveLevelTakeToken = null;
  }

  /// Snapshot the receive order for a new take.
  ///
  /// Both baselines are taken before the take's start command goes out, so a
  /// `device_info`/status frame received earlier but delivered later cannot be
  /// mistaken for the new take's state. `rxSeq` is the real ordering; the
  /// counter is the fallback for fake BLE implementations without it.
  void _sampleTakeBaseline() {
    _takeRxBaseline = _ble.rxSeq;
    _takeInfoBaseline = _deviceInfoPackets;
  }

  void _wirePlayer() {
    _subs.add(
      (playbackStreams?.playerState ?? _player.playerStateStream).listen((s) {
        final wasPlaying = isPlaying;
        isPlaying = s.playing;
        // Clear sticky "正在播放" header once audio is no longer playing.
        if (!s.playing) {
          _clearPlayingStatus();
        }
        if (wasPlaying != s.playing) notifyListeners();
      }),
    );
    // Position is a narrow signal (see [_playbackPosition]): a tick repaints
    // only the transport and never notifies ChangeNotifier watchers, so the
    // library/shell/detail trees cannot rescan per 16–200 ms position event.
    _subs.add(
      (playbackStreams?.position ?? _player.positionStream).listen((pos) {
        position = pos;
      }),
    );
    _subs.add(
      (playbackStreams?.duration ?? _player.durationStream).listen((d) {
        // null or non-positive means unknown; never wipe a loaded duration.
        if (d == null || d <= Duration.zero) return;
        if (d == duration) return;
        duration = d;
        notifyListeners();
      }),
    );
    _subs.add(
      (playbackStreams?.processingState ?? _player.processingStateStream)
          .listen((state) {
            if (state == ProcessingState.completed) {
              isPlaying = false;
              // Leave file loaded so user can scrub / replay from start.
              position = Duration.zero;
              _clearPlayingStatus();
              unawaited(_player.seek(Duration.zero));
              unawaited(_player.pause());
              notifyListeners();
            }
          }),
    );
  }

  /// Drop playback-only status so Home header does not stick on "正在播放".
  void _clearPlayingStatus() {
    final m = statusMessage;
    if (m == null) return;
    if (m.startsWith('正在播放') || m.startsWith('正在准备播放')) {
      statusMessage = null;
    }
  }

  final BleService _ble;
  final PersistedDeviceLoader _persistedDeviceLoader;
  final Duration recordingShortcutScanTimeout;

  /// How long `_startRecordChecked` waits for a fresh `device_info` before it
  /// gives up confirming that the device is idle (it then still starts, but
  /// without an `_AppTake`, so nothing is auto-deleted). Injectable for tests.
  final Duration deviceStartProbeTimeout;

  /// Upper bound on how long a press waits for the previous take's live
  /// transport before the queued start is cancelled. Injectable for tests.
  final Duration startQueueTimeout;

  /// Bounded window a *manual* start gives a pending auto-delete candidate to
  /// finish before `0x18/82 01` goes out (the pre-start drain).
  ///
  /// Only runs after the idle probe proved the device is free; with no pending
  /// candidate the start pays no delay at all. Whatever the drain could not
  /// finish — including a written but unconfirmed delete — is resolved by the
  /// post-take flush, never by relaxing a delete guard.
  final Duration deviceDeletePreStartWait;

  /// Settle time between a realtime `done` final and the first delete flush.
  final Duration deviceDeleteFlushDelay;

  /// Delays for the `hold` retry ladder (at most one entry per retry).
  final List<Duration> deviceDeleteRetryDelays;

  /// Quiet window before a manual delete arms its ACK waiter. Lets a late ACK
  /// from the previous (auto-flush) write land before the new waiter exists.
  final Duration deviceDeleteAckQuietWindow;

  /// Quiet window before a non-coalescing file-list generation starts, so a
  /// page from the previous generation cannot be mistaken for the new one.
  final Duration fileListQuietWindow;

  /// Per-page and whole-run inventory timeouts (test seams: a fake device can
  /// make the confirmation list incomplete without waiting 8/20 real seconds).
  final Duration fileListPageTimeout;
  final Duration fileListRunTimeout;

  /// Upper bound on how long [recheckAndDeleteDeviceCopy] waits for an
  /// already-running delete flush before failing closed.
  final Duration deviceDeleteRecheckWaitTimeout;

  /// Minimum spacing between the automatic recomputes of the cached local
  /// storage total ([localExportBytes]).
  ///
  /// The live stream registers its path on every 160 B slice (~50 Hz), so the
  /// scheduler must be a leading + trailing *throttle*: the first call in a
  /// window refreshes immediately and the rest coalesce into one trailing
  /// refresh, which runs even while the burst continues. A plain debounce
  /// would never fire during a take. Injectable so tests can shorten it.
  final Duration localStorageRefreshMinInterval;

  /// Test seam: when set, audio-profile changes go here instead of
  /// [BridgeService.instance]. Persisted-settings tests must not write the
  /// developer's real `~/Library/Application Support` profile file.
  @visibleForTesting
  final Future<void> Function(AudioProfile profile)? audioProfileSink;

  /// Test seam: see the constructor parameter. Production leaves this null.
  @visibleForTesting
  final Future<void> Function()? localExportScanHook;

  /// Local clock used for the App-take start timestamp and for the local
  /// storage refresh throttle (via `_now`).
  ///
  /// Injectable so timestamp-boundary regressions (device fileIds are
  /// second-granular) and the refresh throttle can be tested deterministically.
  final DateTime Function() _now;

  late final Future<void> _settingsLoaded;
  bool _settingsReady = false;

  /// Whether persisted app settings were adopted (or the load failed and fell
  /// back). The startup/window switches stay disabled until this is true.
  ///
  /// Deliberately separate from [_settingsReady]: that flag also waits for the
  /// take-identity journal and has no completion notification, which would
  /// leave the settings page greyed out indefinitely.
  bool _preferencesReady = false;
  bool get settingsReady => _preferencesReady;

  late final Future<void> _persistedDeviceLoaded;

  /// Serial, latest-wins writer for `bound_device.json`.
  ///
  /// Device persistence is fire-and-forget from several BLE callbacks; without
  /// a queue a delayed write for the previous device can land after the new
  /// device's and resurrect it.
  late final LatestWriteQueue<_DeviceSnapshot> _devicePersist =
      LatestWriteQueue(
        _writeDeviceSnapshot,
        onError: (error, _) =>
            debugPrint('[DeviceStore] queued save failed: $error'),
      );
  final DeviceCrypto _crypto = DeviceCrypto();
  late final WifiExportService _wifi;
  late final RealtimeBleStream _realtime;
  late final BleFilePull _blePull;
  final TakeIdentityStore _takeIdentity;

  /// Injected converter; defaults to [OpusWave.convertRawFile].
  final Future<String> Function(String path) _wavConverter;

  /// Test seam: bounded Opus probe; null means [OpusSampleProbe.check].
  @visibleForTesting
  final Future<OpusSampleVerdict> Function(String path)? opusSampleProbe;

  /// Short-lived memory of failed probes, keyed by path + length + mtime.
  ///
  /// A corrupted `.opus` must not be decoded again on every auto-delete pass,
  /// but a rewritten/repaired file (new key) must retry immediately and every
  /// entry expires, so this can never permanently block a repair.
  final OpusSampleMemory _opusSampleMemory = OpusSampleMemory();

  /// How many times the bounded probe actually decoded (never cache hits).
  @visibleForTesting
  int get opusSampleProbeCountForTesting => _opusSampleProbeCount;
  int _opusSampleProbeCount = 0;

  /// Identity restored from the journal for a take a previous process owned.
  /// It never creates an `_AppTake` (no delete ownership); it only lets a live
  /// start prove that appending to the old export continues the same take.
  TakeIdentity? _restoredTake;

  /// Cache of which negative token belongs to a device-key or background
  /// session in this process.
  final Map<int, TakeOwner> _sessionTokenOwners = <int, TakeOwner>{};

  /// Device-reported current transport file id. Set only by a 1A06/status or a
  /// list that actually named `currentTransportTimestamp`; a bound local
  /// session is not evidence.
  int? _deviceReportedFileId;

  /// File id the most recent stop proof ended (status 0 or a successful App
  /// stop write).
  ///
  /// It belongs to the *next* cold/device take's pre-start set: the device may
  /// still name this file while its RTC timestamp is inside the clock-skew
  /// tolerance. Cleared on a new App start, unbind and dispose; the `1A06`
  /// path bypasses the cold gate, so a legitimate same-second reuse can still
  /// self-rescue.
  int? _lastStoppedFileId;

  /// Raw `currentTransportDuration` from the last list that named the current
  /// transport. Advisory only (unit unverified on hardware).
  int? _currentTransportDuration;

  /// Take generation for *transport reports* (inventory trailers and status
  /// file ids).
  ///
  /// Bumped only when a new take is actually minted: a successful App `01`
  /// that mints the App token, a device-key token, or a new link. Unlike
  /// [_takeEpoch] it is not bumped by `_beginNewLiveSession()`, so a list
  /// request issued after `01` but before the first take frame still belongs
  /// to the new generation. A page requested during the previous take (or its
  /// `status0` inventory) keeps the old stamp and may not rewrite the new
  /// take's duration.
  int _transportReportEpoch = 0;

  /// Epoch that owns [_currentTransportDuration] (null = no current value).
  int? _currentTransportDurationEpoch;

  /// File id the device reported as the current transport *for this take*.
  ///
  /// Only an in-generation page/status writes it; a rejected or old-generation
  /// page leaves it untouched. `_deviceReportsFile` reads this instead of the
  /// raw [_deviceReportedFileId], so a stale page cannot veto an explicit
  /// resume of the file this take really owns.
  int? _identityReportedFileId;

  /// Monotonic time at which the current take was bound to its device file.
  ///
  /// A list generation that started before this instant may name the previous
  /// take's file (a reused id, or a `status0` inventory still in flight) and
  /// therefore cannot supply this take's identity/duration. A restored
  /// identity from the journal starts as [Duration.zero] so a cold-start
  /// inventory is not rejected.
  Duration? _takeBoundAtElapsed;

  /// One-shot arm for the device-key cold-start inventory fallback.
  ///
  /// A device key start (`0x18/82 01`) carries no file id, and the App minted a
  /// device token whose [_takeBoundAtElapsed] is intentionally null until a
  /// live edge. This arm records *that specific* request so only its
  /// `autoRealtime` inventory may supply the first file id. It is never
  /// identity/duration evidence and never changes [_takeBoundAtElapsed].
  _DeviceColdKickArm? _deviceColdKickArm;

  /// Per-token pre-start ledger for the cold/device take.
  ///
  /// The arm is one-shot and is consumed by the first live-start request; this
  /// ledger survives that consumption so a later page cannot kick a file that
  /// existed before the take. It is scoped to [_coldTakePreStartToken]; a new
  /// token replaces the scope. It is cold-gate evidence only and is never
  /// written into the take journal (`fileWasPreExisting` must not change).
  int? _coldTakePreStartToken;
  Set<int> _coldTakePreStartLedger = const <int>{};

  /// Pre-start ids of a retired take, carried into the next arm/ledger.
  ///
  /// A finalize clears `_takeToken`, and the next mint replaces the per-token
  /// ledger, so an id that only the retired take's pre-start inventory named
  /// would become kickable again. This carry is cold-gate evidence only: it
  /// never changes `fileWasPreExisting`, though it does feed the next App
  /// take's `preStartIds` inventory as pre-start evidence. The retired take's
  /// own files are excluded by identity; other ids are kept while they are
  /// inside the device clock-skew window before the retired take's start.
  /// There is no Mac-start upper bound: the device RTC may lead, and an id at
  /// or after the Mac start second can still be a real pre-start file
  /// (ADV④). Older ids are already rejected by [_fileIdFitsTakeStart] on
  /// every later take, and keeping them would reject a legitimate same-id
  /// reuse forever. It is cleared when the next per-token ledger is
  /// established and at every explicit link/device teardown.
  Set<int> _lastStoppedPreStartIds = const <int>{};

  /// The background sink this live-start attempt minted for itself.
  ///
  /// A probe-timeout App start has no `_AppTake` and can be retired by an
  /// unproven `1A06`; the sink then runs under a negative background token
  /// while `_takeToken` is null. Recording that token + file id lets the live
  /// fast paths recognise the sink as this attempt's own (so a later
  /// generation-less single page may still kick), without accepting a sink
  /// left behind by a replaced take. The record also snapshots the pre-start
  /// carry ([_lastStoppedPreStartIds]) at mint time: the retired App take's
  /// pre-start ids must stay rejected even while this attempt's own sink is
  /// live, because the live fast path would otherwise accept them on a
  /// generation-less page (P). Only a token minted while `_takeToken == null`
  /// is recorded, and the getter additionally requires the exact file id, so a
  /// positive App token or a half-open/older sink can never match.
  ///
  /// Cold-gate evidence only: never persisted/journaled, and never an input
  /// to delete policy / claim / take identity / quarantine. Cleared at every
  /// token mint/clear, take reset, stop, link/device teardown and dispose.
  ({int token, int fileId, Set<int> preStartIds})? _attemptBackgroundSink;

  void _clearAttemptBackgroundSink() {
    _attemptBackgroundSink = null;
  }

  int _identityWriteFailures = 0;

  @visibleForTesting
  int get takeIdentityWriteFailuresForTesting => _identityWriteFailures;

  /// In-flight live-stream stop used by [forceDisconnect]; concurrent
  /// shutdown/disconnect callers share it instead of racing two finalizes.
  Future<void>? _realtimeStopInFlight;
  final AudioPlayer _player;

  /// Test seam: replaces the `just_audio` streams [_wirePlayer] subscribes to.
  /// Production leaves this null and listens to the real [AudioPlayer].
  @visibleForTesting
  final PlaybackStreams? playbackStreams;

  /// Test seam: see the constructor parameter. Null in production.
  @visibleForTesting
  final Future<void> Function(String path)? playbackPrepareGate;

  /// Monotonic playback request generation.
  ///
  /// [playExported] holds one generation for its whole async body; every entry
  /// point that may replace the loaded track or stop the player bumps it, and
  /// each continuation re-checks it after every await. A superseded request
  /// must never publish `playingPath`/`isPlaying`/`position`/`duration`/
  /// `errorMessage`/`statusMessage`, nor start playback.
  ///
  /// Known limit: `AudioPlayer.setFilePath` cannot be cancelled. The guard can
  /// keep a stale request from publishing or calling `play()`, but if its
  /// `setFilePath` lands after the newer one the underlying source may still be
  /// swapped; the next user action reloads it.
  int _playbackGeneration = 0;

  /// Ownership token for the prepare window of an in-flight [playExported].
  ///
  /// While a new track is being prepared, playback controls (play/pause, seek,
  /// speed) are unavailable and return silently: they would otherwise capture
  /// the in-progress load's generation and publish stale state for the old
  /// track. The token belongs to the load that installed it, so a superseded
  /// or failed load only releases its own gate in `finally`.
  int _playbackLoadToken = 0;
  int? _activePlaybackLoad;

  bool _isPlaybackControlCurrent(int gen) =>
      !_disposed && gen == _playbackGeneration;

  final List<StreamSubscription> _subs = [];

  /// Narrow playback-position signal.
  ///
  /// Position ticks do not notify [ChangeNotifier] listeners: the library,
  /// shell and detail pages must not rescan/refilter their catalogues for a
  /// transport repaint. Only the inline transport listens here; state edges
  /// (play/pause, duration, completion, track change, stop, speed) still go
  /// through [notifyListeners].
  final ValueNotifier<Duration> _playbackPosition = ValueNotifier(
    Duration.zero,
  );

  /// 本地文件转写的窄信号：逐块只写 value，任务开始与 finally 各
  /// notifyListeners 一次（与 [playbackPosition] 同一模式，避免整页重建）。
  final ValueNotifier<LocalTranscriptionProgress?> _localTranscription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      _localTranscription;

  /// Auto BLE realtime transfer while device is recording (no SoftAP).
  bool autoRealtime = true;
  AudioProfile audioProfile = AudioProfile.shirt;

  /// 实时转写（本地 ASR）总开关。默认关；只在探测可用时被置为 true
  /// （[setAsrEnabled] / 启动回落），持久化见 `AsrSettingsStore`。
  bool asrEnabled = false;

  /// 是否已配置可用的 ASR 服务地址。
  ///
  /// 与设置页的 `configured = _loaded && _settings.hasBaseUrl` 同义；刻意
  /// 不用 [asrEnabled]/`AsrSettings.enabled`（实时开关），否则「实时录音时
  /// 忘了开 ASR」的用户永远看不到本地转写入口。
  bool get asrConfigured => _asr.settings.hasBaseUrl;

  /// The running job that targets [path], matched by file id or exact path.
  LocalTranscriptionProgress? localTranscriptionFor(String path) {
    // Read the public getter so a test double can swap the narrow signal.
    final job = localTranscription.value;
    if (job == null) return null;
    return job.matches(fileId: ExportCatalog.fileIdFromPath(path), path: path)
        ? job
        : null;
  }

  /// Refusal copy when the running job owns [fileId]/[path]; null otherwise.
  ///
  /// Scoped to the one target on purpose: a long transcription must not block
  /// rename/delete/cleanup of every other recording.
  String? _localTranscriptionBlockedReason({int? fileId, String? path}) {
    final job = localTranscription.value;
    if (job == null) return null;
    return job.matches(fileId: fileId, path: path) ? '正在转写录音，请稍后重试' : null;
  }

  /// 被 [setAsrEnabled]/启动路径共享的探测缓存：availability 由
  /// [AsrService.probe] 写入其 health/detail，UI 直接读服务端状态。
  final AsrService _asr;

  /// macOS login-item adapter. Defaults to the MethodChannel bridge; tests
  /// inject a fake that never touches the real login-item database.
  final LoginItemService _loginItemService;

  /// Native window-preference bridge. Best effort: the window may run a build
  /// without the channel, in which case applying preferences is a no-op.
  final WindowPreferencesService _windowPreferencesService;

  /// macOS default-input adapter. Production owns the polling
  /// [MethodChannelAudioInputService]; tests inject a fake.
  final AudioInputService _audioInputService;

  /// True once [startAudioInputMonitoring] has handed the service its
  /// callback, so a repeated call cannot start a second poll timer.
  bool _audioInputMonitoring = false;

  /// Last health pushed by `BridgeService` (main.dart wires the listener).
  ///
  /// Defaults to 「启动中」 on purpose: an unwired controller must not claim the
  /// virtual microphone is healthy, and the settings page renders this value
  /// directly instead of a hardcoded placeholder.
  BridgeHealth bridgeHealth = const BridgeHealth.starting();

  /// Replaces [bridgeHealth] and rebuilds listeners only on a real change:
  /// several helper lines can map to the same health, and the settings page
  /// watches the controller.
  void updateBridgeHealth(BridgeHealth health) {
    if (bridgeHealth == health) return;
    bridgeHealth = health;
    notifyListeners();
  }

  /// System default input as the native probe last reported it.
  ///
  /// A narrow state, like [bridgeHealth]: it is not a fourth bridge axis and
  /// it never enters the 25-key menu bar snapshot. Unknown by default, so an
  /// unwired controller shows no warning.
  AudioInputStatus audioInput = const AudioInputStatus.unknown();

  /// Replaces [audioInput] and notifies only on a real change: the HAL status
  /// changes at human speed, and neither the pushed updates nor the 60 s
  /// fallback poll may rebuild the UI when nothing changed.
  void updateAudioInputStatus(AudioInputStatus next) {
    if (audioInput == next) return;
    audioInput = next;
    notifyListeners();
  }

  /// Starts the default-input poll (Dart side) once. Idempotent; a failed
  /// start is logged and leaves [audioInput] at its conservative default.
  Future<void> startAudioInputMonitoring() async {
    if (_audioInputMonitoring) return;
    _audioInputMonitoring = true;
    try {
      _audioInputService.start(updateAudioInputStatus);
    } catch (error) {
      debugPrint('[AudioInput] start failed: $error');
    }
  }

  /// One attempt to make the virtual microphone the system default input.
  ///
  /// Returns whether the switch is confirmed by the post-attempt read. On
  /// failure (including a sandbox refusal) it opens System Settings → Sound →
  /// Input exactly once and still returns false — success is never faked.
  Future<bool> fixDefaultInput() async {
    var switched = false;
    try {
      switched = await _audioInputService.setDefault();
    } catch (error) {
      debugPrint('[AudioInput] set default failed: $error');
      switched = false;
    }
    try {
      updateAudioInputStatus(await _audioInputService.refresh());
    } catch (error) {
      // Keep the last known status rather than inventing one.
      debugPrint('[AudioInput] refresh after switch failed: $error');
    }
    if (!switched) {
      await openInputSettings();
    }
    return switched;
  }

  /// Opens System Settings → Sound → Input. Returns whether the request was
  /// handed to the system.
  Future<bool> openInputSettings() async {
    try {
      return await _audioInputService.openSettings();
    } catch (error) {
      debugPrint('[AudioInput] open settings failed: $error');
      return false;
    }
  }

  /// Whether the default-input guard may switch the system input back to the
  /// virtual microphone when Bluetooth headphones take it over.
  bool get autoRestoreDefaultInput =>
      _audioInputService.autoRestoreDefaultInput;

  /// Persists the default-input guard through the audio-input adapter and
  /// notifies listeners once the write has completed.
  Future<void> setAutoRestoreDefaultInput(bool value) async {
    await _audioInputService.setAutoRestoreDefaultInput(value);
    if (!_disposed) notifyListeners();
  }

  /// Delete the device-side file after a live microphone session ends. This
  /// only affects files streamed through the app, never standalone Feishu
  /// recordings, and keeps the Mac-local copy for playback/history.
  bool autoDeleteDeviceRecordings = true;

  /// Generate a derived WAV for every finalized recording (default off).
  ///
  /// Only the automatic finalize/pull/Wi-Fi paths honour this flag. The
  /// explicit [exportLocalAsWav] action always converts and is never gated.
  bool autoGenerateWav = false;

  /// Startup/window preferences. Held privately so every change goes through
  /// [setSilentStart] / [setHideOnClose], which persist and roll back.
  bool _silentStart = false;
  bool _hideOnClose = true;

  /// Start with only the menu-bar icon instead of opening the main window.
  bool get silentStart => _silentStart;

  /// Closing the main window hides it to the menu bar. When false the close
  /// button requests a normal app termination (with the usual safe shutdown).
  bool get hideOnClose => _hideOnClose;

  /// Last system-reported login-item state. Null until the settings page asks
  /// for it; never derived from a persisted intent.
  LoginItemState? _loginItemState;
  LoginItemState? get loginItemState => _loginItemState;

  /// Whether a status read or register/unregister request is in flight. The
  /// settings switch is disabled while true.
  bool _loginItemBusy = false;
  bool get loginItemBusy => _loginItemBusy;

  /// Whether the one-time auto-delete disclosure was already dismissed.
  ///
  /// UI-only; never read by delete decisions. Defaults to `false` and is only
  /// adopted from disk by `_loadPersistedSettings` (see
  /// [_autoDeleteNoticeSeenLoaded]).
  bool _autoDeleteNoticeSeen = false;

  /// Set once the persisted settings (including [_autoDeleteNoticeSeen]) were
  /// adopted, or the load failed closed. Until then the notice is hidden and
  /// saves wait for the load instead of stamping the in-memory default.
  bool _autoDeleteNoticeSeenLoaded = false;

  /// App takes the device may still hold. Only a candidate created by
  /// `_handleRealtimeDoneForDeviceDelete` (App start + App stop + a complete
  /// local copy) ever gets here; the key is the device file id.
  final Map<int, _DeleteCandidate> _pendingDeviceDeletes = {};
  _AppTake? _appTake;

  /// Identity of the take the App most recently started on the device.
  ///
  /// Minted for every successful `0x18/82 01` (also when the idle probe timed
  /// out and no `_AppTake` exists), monotonic within the process. It survives a
  /// pause so a long-pause resume can present the same identity to the stream,
  /// and is cleared as soon as a foreign (device-key) take starts or a new App
  /// start resets the session. It is never used as delete proof by itself.
  int? _takeToken;
  int _lastTakeToken = 0;

  /// One-shot hint that the next live start for the same file continues the
  /// take rather than opening it as a new one.
  _ResumeHint? _resumeHint;

  static const DeviceDeletePolicy _deletePolicy = DeviceDeletePolicy();
  static const TakeIdentityPolicy _takeIdentityPolicy = TakeIdentityPolicy();

  /// Bounded, in-memory projection of the delete decision already made for a
  /// device file id; see [deviceDeleteStatusForFileId]. It records the decision
  /// and never feeds back into the policy, the retry ladder or any I/O.
  final Map<int, _DeviceDeleteStatusEntry> _deviceDeleteStatuses = {};
  static const int _deviceDeleteStatusMaxEntries = 64;

  /// Files whose live mirror is short only by the device's finalize tail.
  ///
  /// The D3200 appends a few frames the realtime stream never carries. The
  /// delete policy refuses that mirror (correctly — it is not the complete
  /// file), so the claim waits for the regular background pull to fetch the
  /// exact file. Only after the pull verifies the local `.opus` byte-for-byte
  /// against the manifest may a delete candidate be queued. Claims are
  /// in-memory only: a restart keeps the device file.
  final Map<int, _OfflineDeleteClaim> _offlineDeleteClaims = {};

  /// Disk facts per local export path; the completeness verdict is always
  /// recomputed from these (never cached). Pruned whenever the catalogue is
  /// rebuilt so a deleted/renamed/quarantined path cannot keep an entry.
  final Map<String, _LocalFileFacts> _localFileFacts = {};

  /// Per-directory metadata snapshots shared by every local-facts read entry.
  final Map<String, _LocalDirSnapshot> _localDirSnapshots = {};
  int _localFactsReadGeneration = 0;
  final Set<String> _localFactsRecheckedCandidates = {};

  /// How many candidate paths actually reached [_localFileFactsFor].
  ///
  /// Diagnostic for the device tab: one build must probe each candidate path
  /// once (and must not re-scan the inventory per row). Counted at the entry,
  /// before the stat, so a length+mtime cache hit still counts as a probe of
  /// that path.
  @visibleForTesting
  int get localFileFactsProbeCountForTesting => _localFileFactsProbeCount;
  int _localFileFactsProbeCount = 0;

  /// Number of per-file stat syscalls performed by the local-facts snapshot
  /// path (cold snapshot builds and at most one verification stat per inexact
  /// candidate per read entry).
  @visibleForTesting
  int get localFileStatCountForTesting => _localFileStatCount;
  int _localFileStatCount = 0;

  /// Number of directory stat calls performed by the local-facts snapshot.
  @visibleForTesting
  int get localDirStatCountForTesting => _localDirStatCount;
  int _localDirStatCount = 0;

  /// Drops all cached local facts and directory snapshots.
  @visibleForTesting
  void invalidateLocalFileFactsForTesting() => _invalidateAllLocalFacts();

  void _beginLocalFactsRead() {
    _localFactsReadGeneration++;
    _localFactsRecheckedCandidates.clear();
  }

  void _invalidateAllLocalFacts() {
    _localDirSnapshots.clear();
    _localFileFacts.clear();
    _localFactsRecheckedCandidates.clear();
  }

  /// A cached WAV header duration older than this is re-read.
  ///
  /// length+mtime cannot detect a same-size, same-timestamp rewrite, so the
  /// parsed header gets its own short lifetime. Delete confirmations bypass
  /// the cache entirely ([hasLocalExportCopyFresh]).
  static const Duration _localWavHeaderTtl = Duration(seconds: 2);

  bool _deviceDeleteFlushRunning = false;

  /// Completion signal for the single-flight delete flush currently running.
  ///
  /// Completed and cleared in the flush's `finally` and by [dispose], so a
  /// recheck waiting for the lane is woken without polling. Clearing is
  /// identity-checked so an older flush can never clear a newer generation.
  Completer<void>? _deviceDeleteFlushSettled;
  Timer? _deviceDeleteRetryTimer;
  Timer? _deviceDeleteFlushTimer;
  int _deviceDeleteRetryAttempts = 0;

  /// A flush became due while [`_deviceDeleteFlushRunning`] was true (a new
  /// candidate, or an inventory generation that unblocked one). The running
  /// flush re-schedules exactly once when it finishes.
  bool _deviceDeleteDirty = false;

  // ── Serial wire channel ───────────────────────────────────────────────
  //
  // `BleService.writeCommand` has neither a timeout nor cancellation, and BLE
  // writes are not safe to interleave. Every write — controller commands
  // (`0x18/82`, `1B/0E`, `1A/10`, `0x2E/01`, `1A/11`) and the streaming
  // services (realtime `1A/07`, offline pull, Wi-Fi export) — goes through one
  // [WireArbiter]. It is strictly FIFO, so queue order is wire order: a
  // `1A/07` enqueued before a takeover's `1A/11` is always written before it,
  // and a stale queued `1A/07` can be tombstoned through a `stillValid` guard.
  // The arbiter owns the deadlines (interactive 2 s, transport 5 s, streaming
  // 10 s, background 1 s); a stuck interactive frame therefore cannot be
  // blocked forever by a streaming write — it times out and the link is torn
  // down, exactly like the old per-write timeout.
  late final WireArbiter _wire;

  /// Queued + in-flight wire writes. Read-only diagnostic for tests.
  @visibleForTesting
  int get pendingWireWrites => _wire.pendingCount;

  int _interactiveWriteDepth = 0;
  bool _wireBroken = false;

  /// The offline pull currently owning the shared [BleFilePull]. A live start
  /// cancels it and waits for the sink/subscription to close before writing
  /// `1A/11` and opening the realtime sink.
  Future<void>? _pullInFlight;

  /// Sticky "a pull may have left a device-side transport behind" flag.
  ///
  /// Set only when [BleFilePull.onTransportStart] fires, i.e. when the pull is
  /// about to submit its `1A/07`; cleared only when the pull future completes
  /// normally with the same generation. A cancelled/failed pull keeps it set,
  /// because the device may still be draining that transport. A normal pull
  /// finishing must *not* force a takeover+head barrier on the live take that
  /// follows it.
  bool _pullTransportMayBeLive = false;

  /// Bumped whenever a pull's transport claim is invalidated (takeover,
  /// yield/cancel, stop, disconnect). A queued pull `1A/07` whose generation no
  /// longer matches is tombstoned by the arbiter instead of being written.
  int _pullTransportGeneration = 0;

  /// Bumped by stop/disconnect. A live-start attempt (or its queued `1A/11`)
  /// whose generation is no longer current must abort instead of opening a
  /// session on a take the user already ended.
  int _liveStartGeneration = 0;

  /// The one live-start runner. Requests are latest-wins: a newer file id
  /// replaces the queued one and the runner picks it up after the current
  /// attempt settles.
  Future<void>? _liveStartRunning;
  int? _liveStartQueuedFileId;

  /// Take token that owns [_liveStartQueuedFileId].
  ///
  /// The queued id is latest-wins, but a target from a previous take must
  /// neither dedupe nor raise the kick guard for a newer take that happens to
  /// start the same file id.
  int? _liveStartQueuedToken;

  /// The file id the runner is currently starting.
  ///
  /// The queued id is cleared before the start awaits the wire, so this is the
  /// only in-flight evidence for [_currentTakeKickGuardId]: without it an old
  /// single page could queue behind the start and supersede it. Cleared by the
  /// attempt itself, stop, disconnect and dispose.
  int? _liveStartInFlightFileId;

  /// Take token that owns [_liveStartInFlightFileId]. An attempt still settling
  /// from a previous take must not block a newer take's lower file id.
  int? _liveStartInFlightToken;

  // ── Take correlation ──────────────────────────────────────────────────
  /// Receive-order boundary of the current take (see [_sampleTakeBaseline]).
  int _takeRxBaseline = 0;
  int _takeInfoBaseline = 0;

  /// Receive-order boundary sampled when `connect()` starts. A `device_info`
  /// with `rxSeq <= this` was received before/while the link was established
  /// and must not be adopted after the new device becomes active.
  int _deviceInfoRxBaseline = 0;

  /// Whether `device_info` packets from the current link may update [info].
  ///
  /// Starts `true` so tests that set `connected = true` directly (without a
  /// connection-state event) keep working. `connect()` sets it false before
  /// the handshake and true only after the link is ready; drop/force/failure
  /// set it false.
  bool _acceptDeviceInfo = true;

  /// True after this App's start command was accepted for the current take.
  /// A take started with the device key is not App-owned and must not become
  /// an unknown take at drop/shutdown.
  bool _appTakeStarted = false;

  /// Device ids whose App-started take was live when the link dropped, so
  /// that device may still hold it open. Entries are kept per recorder: a
  /// switch to B must not erase A's unresolved take. A null entry is an
  /// unknown-owner wildcard. Cleared only by a fresh device/status proof for
  /// the matching device (or explicit teardown paths that clear all state).
  final Set<String?> _deviceTakeMayBeOpenDevices = <String?>{};

  /// Bumped for every new BLE link. Device-action ACKs carry no id, so they
  /// are matched against the action that was in flight on this link.
  int _connectionEpoch = 0;

  /// Generation of the current [connect] chain. Bumped when a chain starts and
  /// when an explicit teardown/dispose lands, so a late continuation can never
  /// publish `connected = true`, start polling or keep talking to a dead link.
  int _connectAttemptEpoch = 0;

  /// The connect attempt currently owning the controller's connect state, or
  /// null once it completed / was torn down. Used to release a claimed
  /// recording shortcut only on the attempt that still owns the state.
  int? _activeConnectAttemptEpoch;

  /// True when the chain that captured [epoch] no longer owns the state.
  bool _connectChainSuperseded(int epoch) =>
      _disposed ||
      epoch != _connectAttemptEpoch ||
      !connected ||
      !_ble.isConnected;

  /// True while the handshake that captured [epoch] still belongs to a live
  /// link. A finished handshake on a dead link must publish nothing.
  bool _handshakeSessionAlive(int epoch) =>
      !_disposed &&
      epoch == _connectAttemptEpoch &&
      connected &&
      _ble.isConnected;

  /// True while [epoch] still owns the current connect generation on a live
  /// controller state. Unlike [_handshakeSessionAlive], a wire deadline that
  /// disconnects the underlying link does not supersede the epoch: that
  /// failure belongs to this link and must still be reported. A teardown, a
  /// drop, a new connect attempt or dispose must publish nothing late.
  bool _handshakeEpochCurrent(int epoch) =>
      !_disposed && epoch == _connectAttemptEpoch && connected;

  void _restoreReadyAfterHandshake(int epoch) {
    if (_handshakeSessionAlive(epoch) && phase == AppPhase.busy) {
      phase = AppPhase.ready;
    }
  }

  /// The reset/sync command still waiting for its ACK, if any.
  _PendingDeviceAction? _pendingDeviceAction;

  /// Reset/sync feedback scoped to the device that produced it.
  ///
  /// Deliberately separate from [statusMessage]: a battery/charging push or
  /// reconnect must not overwrite an actionable reset/sync result.
  String? _deviceActionMessage;
  String? _deviceActionMessageDeviceId;
  bool deviceActionFailed = false;

  /// A real reset can reboot the device before its ACK is delivered; the ACK
  /// is still trusted for this window even though the link epoch changed.
  static const Duration _resetActionDropWindow = Duration(seconds: 30);

  /// Incremented for each new live take; async status work captures it.
  int _takeEpoch = 0;

  /// Take epoch in which the App itself sent `0x18/82 02`.
  int _appPauseEpoch = -1;

  /// Non-App `status 2` is only a claim for 2 s: a late/duplicate pause frame
  /// from the previous take must not latch `_appTake.paused` on the new one.
  Timer? _pauseClaimTimer;

  /// Settle window for [_armPauseClaim].
  ///
  /// Production keeps the historical 2 s. It is a test seam so the claim can
  /// be observed without racing the 2 s App-stop fallback.
  @visibleForTesting
  Duration pauseClaimSettle = const Duration(seconds: 2);

  /// Synchronous byte baseline captured when a pause claim was armed.
  ///
  /// The delivered `realtimeState` may lag behind the stream by one throttled
  /// progress window; trailing pre-pause bytes up to this baseline are a
  /// catch-up, not proof that the take moved on.
  int _pauseClaimBytes = 0;

  /// Take epoch in which this take produced live evidence.
  ///
  /// Set only when the live stream reports *new bytes* attributed to this
  /// take. A pause claim confirmed by the 2 s timer requires `== _takeEpoch`:
  /// a cold take that never opened live transport (R1/R6), or one whose start
  /// was only requested (the sink may still be at zero slices), must not be
  /// paused by a duplicated `02` from the previous take. A live-start request
  /// is transport intent, not evidence. It stays an epoch latch rather than a
  /// direct `realtimeState.bytesReceived > 0` check because bytes can survive
  /// from the previous take; they are only trustworthy together with the token
  /// scope in [_realtimeStateBelongsToCurrentTake].
  int _takeLiveEvidenceEpoch = -1;

  /// Token/file pair this take was named by its own `1A06`.
  ///
  /// A `1A06` is the only status-1 frame that carries a file id, so it is the
  /// proof that the take already has a file before its first live edge. The
  /// cold autoRealtime kick also binds `_currentRecording.fileId` (before the
  /// 1A/07 completes), so that field alone cannot tell a named take from a
  /// cold one. Used by the pause-claim exception only; scoped to the token and
  /// cleared by [_resetTakeScopedLatches].
  int? _takeStatusNamedToken;
  int? _takeStatusNamedFileId;

  /// A silent `device_info` request is awaiting its answer; that answer must
  /// update battery/info but not the user-facing status line.
  bool _silentDeviceInfoAwaiting = false;

  /// One background write at a time. A lost silent reply must not pile one
  /// `device_info` per poll tick behind the previous one.
  bool _silentWriteInFlight = false;

  /// Shared ECDH handshake: concurrent callers (connect, auto transfer, live
  /// start) must not race multiple `0x2E/01` exchanges on the same session.
  Future<bool>? _encryptInFlight;

  /// Connect-attempt epoch that owns the pending ECDH response, or null when
  /// no handshake is waiting. A late reply from a torn-down/previous link must
  /// never complete a newer handshake or restore `encryptReady`.
  int? _encryptHandshakeEpoch;

  /// Device files with a manual delete in flight. Added synchronously before
  /// the first `await`, so a repeated tap while the serial lock is queued is
  /// rejected as `busy` instead of sending a second delete.
  final Set<int> deletingDeviceFileIds = {};

  /// Monotonic clock for ACK windows. Deliberately independent of [_now]:
  /// tests inject a frozen wall clock for fileId boundaries, which would make
  /// an elapsed-time calculation never expire.
  final Stopwatch _deleteClock = Stopwatch()..start();

  /// Completion time of the last successful `1A/10` write (auto or manual).
  Duration? _lastDeleteWriteElapsed;

  /// Arrival time of the last `1A/10` ACK. A late ACK from a previous write is
  /// indistinguishable from the current one, so the quiet window before the
  /// next arm must account for ACK traffic too.
  Duration? _lastDeleteAckElapsed;

  /// When the current manual ACK waiter was armed (before the write).
  Duration? _deviceDeleteAckArmedElapsed;

  /// At most one manual ACK waiter may exist: the delete ACK carries no fileId.
  Completer<_DeleteAck>? _deviceDeleteAckWaiter;

  /// Number of manual delete flows (single or batch) currently active.
  ///
  /// A bool is not enough: a second delete for a different id starts before it
  /// gets the serial lock, so the first flow's `finally` would clear the flag
  /// while the second still waits for its ACK. That ACK would then take the
  /// generic "file deleted + publish a list" branch and a `1A/0E` page could
  /// rewrite `files` before the confirmation list.
  int _deviceDeleteConfirmationDepth = 0;
  bool get _deviceDeleteConfirmationActive =>
      _deviceDeleteConfirmationDepth > 0;

  /// Serial lock for every device-delete write (auto flush + manual).
  Future<void> _deviceDeleteLock = Future<void>.value();

  static const Duration _deleteAckTimeout = Duration(milliseconds: 1500);

  /// Serialises `startRecord()`: the idle probe can take up to
  /// [deviceStartProbeTimeout], during which `recording` is still false, so a
  /// second tap would otherwise send a second start and replace the take token.
  bool _startRecordInFlight = false;

  /// True from the moment a proven-idle device starts its pre-start delete
  /// drain until `0x18/82 01` was applied (`_applyRecordStatus(1)`).
  ///
  /// Two jobs while it is set:
  ///  * it is a `currentlyRecording` fact for the auto-delete flush, so no
  ///    delete is *decided* in this window;
  ///  * it is the `stillValid` tombstone of every non-drain `1A/10` write, so
  ///    a delete enqueued before the start cannot land after the new take.
  /// The drain itself bypasses it: it runs before `01` and holds the delete
  /// lock, and its write must be on the wire before the start command.
  bool _takeStartInProgress = false;

  /// A start pressed while the previous take's live transport was still
  /// finishing. The command itself is deferred; no session, no `_AppTake` and
  /// no `0x18/82 01` exists until the queue flushes.
  bool _startQueued = false;
  Timer? _startQueueTimer;
  bool _startQueueFlushScheduled = false;

  /// Which press the queued start belongs to: null for a normal press, the
  /// self-test attempt id for a self-test press.
  ///
  /// A takeover (normal start / stop / disconnect / timeout) must tell the
  /// self-test that its attempt was abandoned, so it never adopts the token of
  /// the take that replaced it.
  int? _startQueuedAttemptId;

  /// Short-lived “已取消自动开始” notice, independent of [statusMessage] so a
  /// realtime final arriving right after the cancel cannot hide it.
  bool _startCancelNotice = false;
  Timer? _startCancelNoticeTimer;

  void _showStartCancelNotice() {
    _startCancelNotice = true;
    _startCancelNoticeTimer?.cancel();
    _startCancelNoticeTimer = Timer(const Duration(seconds: 6), () {
      _startCancelNoticeTimer = null;
      if (!_startCancelNotice || _disposed) return;
      _startCancelNotice = false;
      notifyListeners();
    });
  }

  /// Fresh `device_info` packets seen; fallback ordering for BLE fakes that do
  /// not provide a receive sequence ([BleService.rxSeq]).
  int _deviceInfoPackets = 0;
  Completer<bool?>? _startProbe;

  /// Any `device_info` with `rxSeq > this` was received after the probe request
  /// was issued, even if the async stream delivers it later.
  int _startProbeRxBaseline = 0;

  /// Fallback counter boundary, sampled after the write so a packet delivered
  /// while the request was being written is not mistaken for an answer.
  int _startProbeFallbackBaseline = 0;
  bool _startProbeFallbackArmed = false;
  int get pendingDeviceDeleteCount => _pendingDeviceDeletes.length;

  /// Read-only delete-decision snapshot for [fileId], or null when no decision
  /// exists for it.
  ///
  /// Null means “the App made no delete decision”: a device-key/paused/
  /// interrupted take that never produced a candidate, a file belonging to
  /// another recorder, an evicted record (the map is capped), or a disposed
  /// controller. A null must never be rendered as “confirmed”.
  ///
  /// O(1) map lookup. It deliberately does not call the policy, retry a
  /// delete, request an inventory or touch the local file, so reading it can
  /// never change the delete outcome.
  DeviceDeleteStatus? deviceDeleteStatusForFileId(int? fileId) {
    if (_disposed || fileId == null) return null;
    final entry = _deviceDeleteStatuses[fileId];
    if (entry == null) return null;
    if (entry.deviceId != _currentDeviceId) return null;
    return entry.status;
  }

  /// Whether a recheck may not start or queue a candidate right now.
  ///
  /// Checked both at entry and after waiting for the running delete flush:
  /// state that became busy or was torn down while waiting fails closed
  /// instead of queueing a candidate from a stale snapshot.
  bool get _deviceDeleteRecheckBlocked =>
      _disposed ||
      !autoDeleteDeviceRecordings ||
      !connected ||
      !_ble.isConnected ||
      recording ||
      recordingPaused ||
      deviceTakeMayBeOpen ||
      realtimeState.active ||
      _takeStartInProgress ||
      isWifiExportSession ||
      isExporting ||
      _autoTransferRunning ||
      _bleBatchDownloadRunning ||
      downloadingFileId != null ||
      _wavCleanupRunning;

  /// Re-checks one kept/unknown device-delete decision with the same policy and
  /// fresh facts, then tries the ordinary delete flush once when allowed.
  ///
  /// Owned by the same process only: the decision table is in-memory, so an
  /// entry from before a restart simply has no decision to recheck. Every
  /// refusal, missing proof or uncertain list outcome is `unavailable` with no
  /// delete write.
  Future<DeviceDeleteRecheckResult> recheckAndDeleteDeviceCopy(
    int fileId,
  ) async {
    if (fileId <= 0 || _deviceDeleteRecheckBlocked) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    final entry = _deviceDeleteStatuses[fileId];
    if (entry == null || entry.deviceId != _currentDeviceId) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    final stage = entry.status.stage;
    if (stage == DeviceDeleteStage.unknown) {
      return _recheckUnknownDeviceDelete(fileId, entry);
    }
    if (stage != DeviceDeleteStage.kept) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    final snapFacts = entry.facts;
    final snapAt = entry.finalizedAtElapsed;
    final snapToken = entry.takeToken;
    final snapPath = entry.exactPath;
    if (snapFacts == null ||
        snapAt == null ||
        snapToken == null ||
        snapPath == null ||
        snapAt == Duration.zero) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    if (!_takeIdentity.enabled || _takeIdentity.loadFailed) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    final identity = _takeIdentity.identityForFile(fileId);
    if (identity == null) return const DeviceDeleteRecheckResult.unavailable();
    final identityPath = identity.exactPath;
    if (identityPath == null) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    if (identity.token != snapToken ||
        !p.equals(p.absolute(identityPath), p.absolute(snapPath))) {
      return const DeviceDeleteRecheckResult.kept(
        DeviceDeleteReason.fileIdReused,
      );
    }
    if (identity.owner != TakeOwner.app ||
        identity.phase != TakePhase.finalized ||
        identity.deviceSerial != entry.deviceId ||
        identity.fileIdWasPreExisting ||
        identity.identityUnproven ||
        snapFacts.fileIdWasPreExisting ||
        snapFacts.identityUnproven ||
        _takeIdentity.hasUnpersistedToken(snapToken)) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    var opusExists = false;
    var opusLength = -1;
    try {
      final file = File(snapPath);
      opusExists = file.existsSync();
      if (opusExists) opusLength = file.lengthSync();
    } catch (_) {}
    final rebuiltFacts = DeviceDeleteFacts(
      autoDeleteEnabled: autoDeleteDeviceRecordings,
      hasAppTake: snapFacts.hasAppTake,
      appStopRequested: snapFacts.appStopRequested,
      takePaused: snapFacts.takePaused,
      takeInterrupted: snapFacts.takeInterrupted,
      takeFileId: snapFacts.takeFileId,
      finalFileId: snapFacts.finalFileId,
      bytesReceived: snapFacts.bytesReceived,
      sequenceGaps: snapFacts.sequenceGaps,
      resumedSession: snapFacts.resumedSession,
      integritySuspect: snapFacts.integritySuspect,
      opusExists: opusExists,
      opusLength: opusLength,
      devicePayloadBytes: _devicePayloadBytesFor(fileId),
      currentlyRecording: false,
      realtimeActive: false,
      fileIdWasPreExisting: snapFacts.fileIdWasPreExisting,
      identityUnproven: snapFacts.identityUnproven,
    );
    final decision = _deletePolicy.decide(rebuiltFacts);
    if (decision == DeleteDecision.drop) {
      final reason = _keptReasonForFacts(rebuiltFacts);
      _recordDeviceDeleteStatus(
        fileId: fileId,
        stage: DeviceDeleteStage.kept,
        reason: reason,
        localCopyConfirmed: _factsLocalCopyConfirmed(rebuiltFacts),
        deviceId: entry.deviceId,
        facts: rebuiltFacts,
        finalizedAtElapsed: snapAt,
        takeToken: snapToken,
        exactPath: snapPath,
      );
      return DeviceDeleteRecheckResult.kept(reason);
    }
    if (decision == DeleteDecision.hold) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    final candidate = _DeleteCandidate(
      deviceId: entry.deviceId,
      fileId: fileId,
      opusPath: snapPath,
      exactPath: snapPath,
      takeToken: snapToken,
      bytesReceived: rebuiltFacts.bytesReceived,
      sequenceGaps: rebuiltFacts.sequenceGaps,
      resumedSession: rebuiltFacts.resumedSession,
      integritySuspect: rebuiltFacts.integritySuspect,
      identityUnproven: rebuiltFacts.identityUnproven,
      fileIdWasPreExisting: rebuiltFacts.fileIdWasPreExisting,
      finalizedAtElapsed: snapAt,
      forceProbe: true,
    );
    // Wait for the single-flight flush on a completion signal, bounded by one
    // deadline. The target is re-validated after every wait: another flush or
    // overlapping recheck may have resolved it (deleted/kept/changed) while
    // this call was waiting, and a stale candidate must never be enqueued on
    // top of that outcome. Once the lane is observed idle, queueing and
    // starting the flush happen in the same synchronous turn so a concurrent
    // waiter cannot take the lane in between and leave this flush a no-op.
    final deadline = _deleteClock.elapsed + deviceDeleteRecheckWaitTimeout;
    while (true) {
      if (_deviceDeleteFlushRunning) {
        if (_disposed) return const DeviceDeleteRecheckResult.unavailable();
        final remaining = deadline - _deleteClock.elapsed;
        if (remaining <= Duration.zero) {
          return const DeviceDeleteRecheckResult.unavailable();
        }
        final signal = _deviceDeleteFlushSettled;
        if (signal == null) {
          return const DeviceDeleteRecheckResult.unavailable();
        }
        try {
          await signal.future.timeout(remaining);
        } on TimeoutException {
          return const DeviceDeleteRecheckResult.unavailable();
        }
        continue;
      }
      if (_deviceDeleteRecheckBlocked) {
        return const DeviceDeleteRecheckResult.unavailable();
      }
      final current = _deviceDeleteStatuses[fileId];
      if (current == null || current.deviceId != _currentDeviceId) {
        return const DeviceDeleteRecheckResult.unavailable();
      }
      final currentStage = current.status.stage;
      if (currentStage == DeviceDeleteStage.deleted) {
        return const DeviceDeleteRecheckResult.deleted();
      }
      if (!identical(current, entry)) {
        if (currentStage == DeviceDeleteStage.kept) {
          return DeviceDeleteRecheckResult.kept(current.status.reason);
        }
        return const DeviceDeleteRecheckResult.unavailable();
      }
      if (currentStage != DeviceDeleteStage.kept) {
        return const DeviceDeleteRecheckResult.unavailable();
      }
      _pendingDeviceDeletes[fileId] = candidate;
      await _flushPendingDeviceDeletes();
      break;
    }
    if (_disposed) return const DeviceDeleteRecheckResult.unavailable();
    final after = _deviceDeleteStatuses[fileId];
    if (after == null || after.deviceId != _currentDeviceId) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    final status = after.status;
    if (status.stage == DeviceDeleteStage.deleted) {
      return const DeviceDeleteRecheckResult.deleted();
    }
    if (status.stage == DeviceDeleteStage.kept) {
      return DeviceDeleteRecheckResult.kept(status.reason);
    }
    return const DeviceDeleteRecheckResult.unavailable();
  }

  Future<DeviceDeleteRecheckResult> _recheckUnknownDeviceDelete(
    int fileId,
    _DeviceDeleteStatusEntry entry,
  ) async {
    final candidate = _pendingDeviceDeletes[fileId];
    if (candidate != null &&
        candidate.deviceId == _currentDeviceId &&
        candidate.deleteWritten &&
        candidate.writeCompletedElapsed != null) {
      final evidence = await _confirmAutoDeleteWithList(candidate);
      if (_disposed) return const DeviceDeleteRecheckResult.unavailable();
      if (evidence != _AutoDeleteEvidence.confirmed) {
        return const DeviceDeleteRecheckResult.unavailable();
      }
      return _confirmRecheckDeleted(fileId, entry);
    }
    final snapshot = await _startFileListRun(
      'deleteConfirmRecheck',
      coalesce: false,
      bypassBusyGuard: true,
    );
    if (_disposed) return const DeviceDeleteRecheckResult.unavailable();
    if (!connected ||
        !_ble.isConnected ||
        snapshot.result != _FileListResult.complete ||
        snapshot.suspect ||
        snapshot.generation != _fileListGeneration) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    if (snapshot.files.isEmpty) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    if (snapshot.files.any((f) => f.fileId == fileId)) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    return _confirmRecheckDeleted(fileId, entry);
  }

  Future<DeviceDeleteRecheckResult> _confirmRecheckDeleted(
    int fileId,
    _DeviceDeleteStatusEntry entry,
  ) async {
    _pendingDeviceDeletes.remove(fileId);
    files.removeWhere((f) => f.fileId == fileId);
    selectedFileIds.remove(fileId);
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.deleted,
      reason: DeviceDeleteReason.confirmed,
      localCopyConfirmed: entry.status.localCopyConfirmed,
      deviceId: entry.deviceId,
      facts: entry.facts,
      finalizedAtElapsed: entry.finalizedAtElapsed,
      takeToken: entry.takeToken,
      exactPath: entry.exactPath,
    );
    await _persistSettings();
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
    return const DeviceDeleteRecheckResult.deleted();
  }

  /// Visible so the tail-completion handoff can be tested without a real BLE
  /// pull: the claim itself is created by the drop path, but the transition
  /// after a completed transfer is otherwise private.
  @visibleForTesting
  int get offlineDeleteClaimCount => _offlineDeleteClaims.length;

  @visibleForTesting
  void seedOfflineDeleteClaimForTesting({
    required int fileId,
    required String opusPath,
    required int manifestBytes,
    String? deviceId,
  }) {
    final owner = deviceId ?? _currentDeviceId;
    _offlineDeleteClaims[fileId] = _OfflineDeleteClaim(
      deviceId: owner,
      fileId: fileId,
      opusPath: opusPath,
      manifestBytes: manifestBytes,
    );
  }

  @visibleForTesting
  Future<void> completeOfflineDeleteClaimsForTesting(Set<int> completeIds) =>
      _completeOfflineDeleteClaims(completeIds);

  /// Seeds one queued device-delete candidate. [deleteWritten] reproduces the
  /// window where `1A/10` already went out but no confirmation inventory has
  /// proven the outcome yet.
  @visibleForTesting
  void seedPendingDeviceDeleteForTesting({
    required int fileId,
    required String opusPath,
    bool deleteWritten = false,
    String? deviceId,
    Duration finalizedAtElapsed = Duration.zero,
  }) {
    _pendingDeviceDeletes[fileId] = _DeleteCandidate(
      deviceId: deviceId ?? _currentDeviceId,
      fileId: fileId,
      opusPath: opusPath,
      bytesReceived: 1,
      sequenceGaps: 0,
      resumedSession: false,
      integritySuspect: false,
      finalizedAtElapsed: finalizedAtElapsed,
    )..deleteWritten = deleteWritten;
  }

  @visibleForTesting
  Duration? pendingDeviceDeleteFinalizedAtForTesting(int fileId) =>
      _pendingDeviceDeletes[fileId]?.finalizedAtElapsed;

  @visibleForTesting
  Duration? deviceDeleteStatusFinalizedAtForTesting(int fileId) =>
      _deviceDeleteStatuses[fileId]?.finalizedAtElapsed;

  @visibleForTesting
  void beginDeviceActionScopeForTesting(String? targetId) =>
      _beginDeviceActionScope(targetId);

  /// Stable snapshot of the queued auto-delete ids.
  List<int> get pendingDeviceDeleteIds =>
      _pendingDeviceDeletes.keys.toList()..sort();

  int get localExportCount => exportedPaths.length;
  int get localExportBytes => _localExportBytes;

  /// Device used/total plus local inventory for the recording library header.
  ///
  /// Device sizes are only shown while connected: [lastKnownInfo] survives a
  /// drop but the strip must read `设备存储 —` until the device is back.
  StorageSummary get storageSummary {
    final deviceId = activeDevice?.id ?? lastKnownDevice?.id;
    final deviceInfo = connected ? infoForDevice(deviceId) : null;
    final total = deviceInfo?.totalMemoryKb;
    final free = deviceInfo?.freeMemoryKb;
    int? used;
    if (total != null && free != null) {
      final boundedTotal = total < 0 ? 0 : total;
      used = (total - free).clamp(0, boundedTotal).toInt();
    }
    return StorageSummary(
      deviceUsedKb: used,
      deviceTotalKb: total,
      localCount: localExportCount,
      localBytes: _localExportBytes,
      pendingDeletes: _pendingDeviceDeletes.length,
      autoDeleteEnabled: autoDeleteDeviceRecordings,
      wav: _wavStorage,
    );
  }

  /// Recomputes [localExportBytes] from the files behind [exportedPaths].
  ///
  /// Missing files count as 0 and I/O errors are logged then ignored, so a
  /// half-deleted export never breaks the library. Notifies listeners because
  /// the storage strip reads the cached total.
  Future<void> refreshLocalStorageUsage() async {
    final forceWav = _forceWavScanOnNextRefresh;
    _forceWavScanOnNextRefresh = false;
    final generation = ++_localStorageUsageGeneration;
    final paths = List<String>.of(exportedPaths);
    final livePath = _liveStoragePath;
    final liveBaseline = _liveStorageLength;
    final knownPaths = _localExportBytesPaths;
    final canIncrement =
        livePath != null &&
        liveBaseline != null &&
        knownPaths != null &&
        listEquals(knownPaths, paths) &&
        paths.contains(livePath);
    final int total;
    final int? nextLiveLength;
    final List<String> nextPaths;
    if (canIncrement) {
      final size = _syncStorageSize(livePath);
      total = _localExportBytes - liveBaseline + size;
      nextLiveLength = size;
      nextPaths = knownPaths;
    } else {
      var sum = 0;
      int? liveSize;
      for (final path in paths) {
        final size = _syncStorageSize(path);
        sum += size;
        if (livePath != null && path == livePath) liveSize = size;
      }
      total = sum;
      nextPaths = paths;
      nextLiveLength = livePath == null ? null : (liveSize ?? 0);
    }
    // WAV stats use their own 10 s window; force is only set by an immediate
    // user action (delete/cleanup) so the strip never lags those.
    await _refreshWavStorage(
      force: forceWav,
      includeRunning: !_wavCleanupRunning,
    );
    if (_disposed || generation != _localStorageUsageGeneration) return;
    _localExportBytesPaths = nextPaths;
    _liveStorageLength = nextLiveLength;
    _localExportBytes = total;
    notifyListeners();
  }

  Timer? _localStorageRefreshTimer;
  DateTime? _lastLocalStorageRefreshAt;

  /// Throttles the per-slice calls from the live stream.
  ///
  /// [refreshLocalStorageUsage] stats every export, which must not run at the
  /// realtime state rate (50 Hz). This is a leading + trailing throttle, not a
  /// debounce: the first call outside [localStorageRefreshMinInterval] (or any
  /// [immediate] call) refreshes now, and calls inside the window coalesce into
  /// a single trailing refresh that fires when the window ends — while the
  /// burst is still running. A debounce would be starved for the whole take.
  ///
  /// [immediate] is for one-shot user actions and the end of a take: it also
  /// cancels a pending trailing refresh so the action is reflected at once and
  /// counted only once. The generation guard inside
  /// [refreshLocalStorageUsage] keeps its existing "last starter wins" meaning;
  /// this scheduler changes only *when* refreshes start, never that rule.
  void _scheduleLocalStorageRefresh({bool immediate = false}) {
    if (_disposed) return;
    final now = _now();
    final last = _lastLocalStorageRefreshAt;
    if (immediate ||
        last == null ||
        now.difference(last) >= localStorageRefreshMinInterval) {
      _localStorageRefreshTimer?.cancel();
      _localStorageRefreshTimer = null;
      _lastLocalStorageRefreshAt = now;
      if (immediate) _forceWavScanOnNextRefresh = true;
      unawaited(refreshLocalStorageUsage());
      return;
    }
    // Inside the window: keep exactly one trailing refresh. Never cancel and
    // rebuild it here — a 50 Hz caller would push it out forever.
    var delay = localStorageRefreshMinInterval - now.difference(last);
    // `_now` is wall-clock injectable. A clock that moved backwards would make
    // `now - last` negative and stretch the delay by the rollback amount; clamp
    // it so the strip updates at most one interval late, never an hour late.
    if (delay > localStorageRefreshMinInterval) {
      delay = localStorageRefreshMinInterval;
    } else if (delay.isNegative) {
      delay = Duration.zero;
    }
    _localStorageRefreshTimer ??= Timer(delay, () {
      _localStorageRefreshTimer = null;
      if (_disposed) return;
      _lastLocalStorageRefreshAt = _now();
      unawaited(refreshLocalStorageUsage());
    });
  }

  /// Everything that makes a whole WAV cleanup unsafe. Candidate-level
  /// play/lock checks live in [_verifyWavCandidateForDelete].
  ///
  /// [includeRunning] is false only for the re-checks inside
  /// [executeWavCleanup], which own `_wavCleanupRunning` themselves.
  String? _wavCleanupBlockedReason({bool includeRunning = true}) {
    if (includeRunning && _wavCleanupRunning) {
      return '正在清理 WAV，请稍后重试';
    }
    if (_liveProcessing) return '录音正在使用，请结束后再清理';
    if (recordingPaused) return '录音已暂停，请结束后再清理';
    if (realtimeState.active) return '正在接收录音，请结束后再清理';
    if (deviceTakeMayBeOpen) return '录音状态待确认，请先结束录音';
    if (_liveStartRunning != null) return '正在开始录音，请稍后重试';
    final deviceId = activeDevice?.id ?? lastKnownDevice?.id;
    if (infoForDevice(deviceId)?.recording == true) {
      return '设备正在录音，请结束后再清理';
    }
    final transfer = _transferMutationBlockedReason;
    if (transfer != null) return transfer;
    if (_wavConversions.isNotEmpty) {
      return '正在准备播放文件，请稍后重试';
    }
    if (_finalizingRecordings.isNotEmpty) return '录音正在保存，请稍后重试';
    return null;
  }

  Future<WavCleanupMarkerStore> _wavMarkerStore() async =>
      WavCleanupMarkerStore(await _localExportDirectory());

  /// Lists the exports directory and re-evaluates the cleanup rules.
  ///
  /// The 10 s cache only serves the storage strip; [prepareWavCleanup] and
  /// every delete step force a fresh scan.
  Future<WavCleanupPlan> _scanWavCleanup({
    bool force = false,
    bool includeRunning = true,
  }) async {
    final now = _now();
    final last = _lastWavStorageScanAt;
    if (!force &&
        last != null &&
        !now.isBefore(last) &&
        now.difference(last) < wavStorageScanMinInterval) {
      final cached = _wavCleanupPlan;
      if (cached != null) return cached;
    }
    WavCleanupPlan plan;
    try {
      plan = await WavCleanup.scan(
        exportsDirectory: await _localExportDirectory(),
        catalogPaths: Map<int, String>.of(localPathsByFileId),
        blockedReason: _wavCleanupBlockedReason(includeRunning: includeRunning),
        isLocked: (id, wavPath, opusPath) =>
            _isRecordingAudioLocked(id, wavPath) ||
            _isRecordingAudioLocked(id, opusPath) ||
            // The dry-run must already hide a file whose bytes are being
            // transcribed; the execute path re-checks per candidate.
            _localTranscriptionBlockedReason(fileId: id, path: wavPath) !=
                null ||
            _localTranscriptionBlockedReason(fileId: id, path: opusPath) !=
                null,
        isPlaying: (id, path) => playingPath == path || playingFileId == id,
        // A finalize-tail claim may still need the exact local copy; its
        // device delete must resolve before this WAV may go.
        isClaimed: (id) => _offlineDeleteClaims.containsKey(id),
        now: now,
      );
    } catch (error) {
      debugPrint('[WavCleanup] scan failed: $error');
      plan = const WavCleanupPlan(blockedReason: '无法读取本地录音目录，请稍后重试');
    }
    _lastWavStorageScanAt = now;
    _wavCleanupPlan = plan;
    return plan;
  }

  void _applyWavPlan(WavCleanupPlan plan) {
    _wavStorage = WavStorageBreakdown(
      count: plan.wavCount,
      bytes: plan.wavBytes,
      reclaimableCount: plan.reclaimableCount,
      reclaimableBytes: plan.reclaimableBytes,
      opusCount: plan.opusCount,
      opusBytes: plan.opusBytes,
      incompleteCount: plan.incompleteCount,
      incompleteBytes: plan.incompleteBytes,
      partialWavCount: plan.partialWavCount,
      partialWavBytes: plan.partialWavBytes,
    );
  }

  Future<void> _refreshWavStorage({
    bool force = false,
    bool includeRunning = true,
  }) async {
    final plan = await _scanWavCleanup(
      force: force,
      includeRunning: includeRunning,
    );
    if (_disposed) return;
    _applyWavPlan(plan);
  }

  /// Read-only dry-run for the cleanup sheet. Never deletes or writes markers.
  Future<WavCleanupPlan> prepareWavCleanup() async {
    final plan = await _scanWavCleanup(force: true);
    if (_disposed) return plan;
    _applyWavPlan(plan);
    notifyListeners();
    return plan;
  }

  /// Maps the sheet's id selection onto [plan].
  ///
  /// Returns an empty list when any selected id is no longer a candidate: the
  /// dry-run the user saw is stale, so the whole request is refused rather
  /// than silently deleting a different subset.
  List<WavCleanupCandidate> _selectedCandidates(
    WavCleanupPlan plan,
    Set<int> selection,
  ) {
    final byId = <int, WavCleanupCandidate>{
      for (final candidate in plan.candidates) candidate.fileId: candidate,
    };
    if (selection.any((id) => !byId.containsKey(id))) return const [];
    return [
      for (final candidate in plan.candidates)
        if (selection.contains(candidate.fileId)) candidate,
    ];
  }

  /// Deletes only the WAV halves proven by [WavCleanup], keeping the raw
  /// `.opus`, its transcripts/aliases/duration/metadata and every device-side
  /// delete decision untouched.
  ///
  /// Order is deliberate: metadata is persisted strictly before a marker is
  /// written, the marker is written before the file is unlinked, and every
  /// candidate is re-proved immediately before the unlink. Any failure keeps
  /// the WAV.
  ///
  /// [selectedWavFileIds] is the per-row selection from the cleanup sheet:
  /// `null` keeps the historical "every candidate" behaviour; an empty set is
  /// refused; a selection that names a candidate the plan no longer contains
  /// is refused so the sheet must refresh instead of deleting a different
  /// file than the one the user saw.
  Future<WavCleanupOutcome> executeWavCleanup(
    WavCleanupPlan plan, {
    Set<int>? selectedWavFileIds,
  }) async {
    final blocked = _wavCleanupBlockedReason();
    if (blocked != null) {
      errorMessage = blocked;
      notifyListeners();
      return WavCleanupOutcome(refusedReason: blocked);
    }
    if (plan.blockedReason != null) {
      return WavCleanupOutcome(refusedReason: plan.blockedReason);
    }
    if (plan.candidates.isEmpty) {
      return const WavCleanupOutcome(refusedReason: '没有可清理的 WAV');
    }
    final selection = selectedWavFileIds;
    if (selection != null && selection.isEmpty) {
      return const WavCleanupOutcome(refusedReason: '没有选择要清理的 WAV');
    }
    final requested = selection == null
        ? plan.candidates
        : _selectedCandidates(plan, selection);
    if (requested.isEmpty) {
      return const WavCleanupOutcome(refusedReason: '所选 WAV 已变化，请刷新后重试');
    }
    _wavCleanupRunning = true;
    notifyListeners();
    final failures = <String>[];
    var deleted = 0;
    var freedBytes = 0;
    try {
      // The startup transcript load merges path-keyed sidecars into memory.
      // Copying WAV keys to the Opus key before that merge lands would persist
      // an empty table (32 MB transcripts.json makes the window real), so the
      // cleanup must join it first and refuse if the stored table could not be
      // read at all: persisting then would overwrite bytes nobody read.
      await _transcriptsLoaded;
      if (_transcriptsLoadFailed) {
        const reason = '无法读取本地转写，WAV 已保留';
        errorMessage = reason;
        return WavCleanupOutcome(refusedReason: reason);
      }
      final valid = <WavCleanupCandidate>[];
      for (final candidate in requested) {
        final checked = await _verifyWavCandidateForDelete(candidate);
        if (checked.candidate != null) {
          valid.add(checked.candidate!);
        } else {
          failures.add(
            '${p.basename(candidate.wavPath)}：${checked.failure ?? '已跳过'}',
          );
        }
      }
      if (valid.isEmpty) {
        return WavCleanupOutcome(failed: failures, refusedReason: '没有可清理的 WAV');
      }

      // Copy (never move) path-sidecars to the Opus key first. The WAV keys
      // stay until the unlink succeeds, so a failed persistence leaves the
      // currently displayed WAV row unchanged.
      final textBefore = <String, String?>{};
      final aliasesBefore = <String, Map<String, String>?>{};
      final durationBefore = <String, Duration?>{};
      final metadataBefore = <String, TranscriptMetadata?>{};
      final translationBefore = <String, RecordingTranslation?>{};
      for (final candidate in valid) {
        final text = transcriptsByPath[candidate.wavPath];
        if (text != null) {
          textBefore.putIfAbsent(
            candidate.opusPath,
            () => transcriptsByPath[candidate.opusPath],
          );
          transcriptsByPath[candidate.opusPath] = text;
        }
        final aliases = speakerAliasesByPath[candidate.wavPath];
        if (aliases != null) {
          aliasesBefore.putIfAbsent(
            candidate.opusPath,
            () => speakerAliasesByPath[candidate.opusPath],
          );
          speakerAliasesByPath[candidate.opusPath] = Map<String, String>.from(
            aliases,
          );
        }
        final duration = _localDurations[candidate.wavPath];
        if (duration != null) {
          durationBefore.putIfAbsent(
            candidate.opusPath,
            () => _localDurations[candidate.opusPath],
          );
          _localDurations[candidate.opusPath] = duration;
        }
        final wavKey = _recordingKey(
          fileId: candidate.fileId,
          path: candidate.wavPath,
        );
        final opusKey = _recordingKey(
          fileId: candidate.fileId,
          path: candidate.opusPath,
        );
        if (wavKey == opusKey) continue;
        final metadata = _transcriptMetadata[wavKey];
        if (metadata != null) {
          metadataBefore.putIfAbsent(
            opusKey,
            () => _transcriptMetadata[opusKey],
          );
          _transcriptMetadata[opusKey] = metadata;
        }
        final translation = _recordingTranslations[wavKey];
        if (translation != null) {
          translationBefore.putIfAbsent(
            opusKey,
            () => _recordingTranslations[opusKey],
          );
          _recordingTranslations[opusKey] = translation;
        }
      }

      try {
        await _persistTranscripts(strict: true);
      } catch (error) {
        logAppError('WAV 清理前保存转写失败', error);
        for (final entry in textBefore.entries) {
          final value = entry.value;
          if (value == null) {
            transcriptsByPath.remove(entry.key);
          } else {
            transcriptsByPath[entry.key] = value;
          }
        }
        for (final entry in aliasesBefore.entries) {
          final value = entry.value;
          if (value == null) {
            speakerAliasesByPath.remove(entry.key);
          } else {
            speakerAliasesByPath[entry.key] = value;
          }
        }
        for (final entry in durationBefore.entries) {
          final value = entry.value;
          if (value == null) {
            _localDurations.remove(entry.key);
          } else {
            _localDurations[entry.key] = value;
          }
        }
        for (final entry in metadataBefore.entries) {
          final value = entry.value;
          if (value == null) {
            _transcriptMetadata.remove(entry.key);
          } else {
            _transcriptMetadata[entry.key] = value;
          }
        }
        for (final entry in translationBefore.entries) {
          final value = entry.value;
          if (value == null) {
            _recordingTranslations.remove(entry.key);
          } else {
            _recordingTranslations[entry.key] = value;
          }
        }
        const reason = '无法保存转写，WAV 已保留';
        errorMessage = reason;
        return WavCleanupOutcome(
          failed: [...failures, reason],
          refusedReason: reason,
        );
      }

      final markers = await _wavMarkerStore();
      for (final candidate in valid) {
        final checked = await _verifyWavCandidateForDelete(candidate);
        if (checked.candidate == null) {
          failures.add(
            '${p.basename(candidate.wavPath)}：${checked.failure ?? '已跳过'}',
          );
          continue;
        }
        final confirmed = checked.candidate!;
        final marker = WavCleanupMarker(
          fileId: confirmed.fileId,
          fingerprint: confirmed.proof.fingerprint,
          wavLabel: confirmed.label,
        );
        if (!await markers.write(marker)) {
          failures.add('${p.basename(confirmed.wavPath)}：无法记录清理状态');
          continue;
        }
        final again = await _verifyWavCandidateForDelete(confirmed);
        if (again.candidate == null) {
          await markers.remove(confirmed.fileId);
          failures.add(
            '${p.basename(confirmed.wavPath)}：${again.failure ?? '已跳过'}',
          );
          continue;
        }
        // `_offlineDeleteClaims` is only written under
        // [_withDeviceDeleteLock], so the final gate and the unlink must
        // share that lock — otherwise a finalize-tail claim created after the
        // verify above would find its local `.opus` already deleted. Only
        // synchronous re-checks (claim, recording locks, playback) plus the
        // one unlink run inside; the heavy proof stayed outside, and each
        // candidate takes the lock separately so a long delete flush delays
        // this cleanup instead of deadlocking it.
        final lockFailure = await _withDeviceDeleteLock<String?>(() async {
          if (_offlineDeleteClaims.containsKey(confirmed.fileId)) {
            return '设备端删除待确认，暂不清理';
          }
          if (_isRecordingAudioLocked(confirmed.fileId, confirmed.wavPath) ||
              _isRecordingAudioLocked(confirmed.fileId, confirmed.opusPath)) {
            return '录音正在使用';
          }
          if (playingPath == confirmed.wavPath ||
              playingPath == confirmed.opusPath ||
              playingFileId == confirmed.fileId) {
            return '正在播放';
          }
          try {
            await File(confirmed.wavPath).delete();
          } catch (error) {
            logAppError('WAV 清理删除失败 ${confirmed.wavPath}', error);
            return '无法删除，请稍后重试';
          }
          return null;
        });
        if (lockFailure != null) {
          await markers.remove(confirmed.fileId);
          failures.add('${p.basename(confirmed.wavPath)}：$lockFailure');
          continue;
        }
        deleted++;
        freedBytes += confirmed.wavBytes;
        // The derived WAV is gone, so a remembered background conversion
        // failure for this take must not keep suppressing a future rebuild.
        _forgetFailedBackgroundWavConversion(confirmed.fileId);
        final remaining = exportedPaths
            .where((path) => path != confirmed.wavPath)
            .toList();
        // A test or a partial catalogue may not have registered the Opus yet;
        // the retained file is the new local path either way.
        if (!remaining.contains(confirmed.opusPath)) {
          remaining.add(confirmed.opusPath);
        }
        _replaceExportedPaths(remaining);
        transcriptsByPath.remove(confirmed.wavPath);
        speakerAliasesByPath.remove(confirmed.wavPath);
        _localDurations.remove(confirmed.wavPath);
        _localFileFacts.remove(confirmed.wavPath);
        final wavKey = _recordingKey(
          fileId: confirmed.fileId,
          path: confirmed.wavPath,
        );
        final opusKey = _recordingKey(
          fileId: confirmed.fileId,
          path: confirmed.opusPath,
        );
        if (wavKey != opusKey) {
          _transcriptMetadata.remove(wavKey);
          _recordingTranslations.remove(wavKey);
        }
        if (confirmed.label.isNotEmpty) {
          _wavCleanupLabels[confirmed.fileId] = confirmed.label;
        } else {
          _wavCleanupLabels.remove(confirmed.fileId);
        }
        if (expandedLocalPath == confirmed.wavPath) {
          expandedLocalPath = confirmed.opusPath;
        }
      }

      // The marker already makes the first post-restart scan skip conversion;
      // this second (non-strict) write drops the now-deleted WAV path keys.
      try {
        await _persistTranscripts();
      } catch (error) {
        logAppError('WAV 清理后保存转写失败', error);
      }
      _forceWavScanOnNextRefresh = true;
      await refreshLocalStorageUsage();
      statusMessage = failures.isEmpty
          ? '已清理 $deleted 个 WAV，释放 ${StorageSummary.formatBytes(freedBytes)}'
          : '已清理 $deleted 个 WAV，${failures.length} 个已保留';
      errorMessage = failures.isEmpty ? null : failures.join('\n');
      return WavCleanupOutcome(
        deleted: deleted,
        freedBytes: freedBytes,
        failed: failures,
      );
    } finally {
      _wavCleanupRunning = false;
      _lastWavStorageScanAt = null;
      notifyListeners();
    }
  }

  /// Removes stale `.wav.part` / `.opus.part` leftovers left by a killed
  /// conversion or pull.
  ///
  /// Deliberately separate from [executeWavCleanup]: it writes no marker,
  /// touches no transcript/metadata/device-delete claim and takes no device
  /// delete lock, because deleting a transient partial file never changes the
  /// final `.opus`/`.wav`. Failures are reported only through the returned
  /// outcome and never replace [errorMessage].
  ///
  /// The safety critical part is synchronous: after the listing, each
  /// candidate's live gate ([_wavCleanupBlockedReason], the per-id conversion/
  /// pull check), its `statSync` fingerprint and its `deleteSync` run in the
  /// same event-loop turn. An `await` between them would let a new conversion
  /// register and open the same `<id>.wav.part` before the unlink. Any busy
  /// owner stops the whole remaining batch; a file whose size/mtime changed
  /// since the listing is skipped. `.opus.incomplete` is never touched.
  Future<WavCleanupOutcome> executePartialCleanup() async {
    final blocked = _wavCleanupBlockedReason();
    if (blocked != null) {
      return WavCleanupOutcome(refusedReason: blocked);
    }
    final List<WavCleanupEntry> entries;
    try {
      entries = await WavCleanup.entries(await _localExportDirectory());
    } catch (error) {
      logAppError('部分文件清理扫描失败', error);
      return const WavCleanupOutcome(refusedReason: '无法读取本地录音目录，请稍后重试');
    }
    final candidates = WavCleanup.stalePartialEntries(entries, now: _now());
    if (candidates.isEmpty) {
      return const WavCleanupOutcome(refusedReason: '没有可清理的未完成文件');
    }

    var deleted = 0;
    var freedBytes = 0;
    final failed = <String>[];
    String? stopReason;
    for (final candidate in candidates) {
      // ── synchronous critical section: gate → statSync → deleteSync ──
      final currentBlocked = _wavCleanupBlockedReason();
      if (currentBlocked != null) {
        stopReason = currentBlocked;
        break;
      }
      final id = candidate.fileId;
      if (_partialCleanupBusyForId(id) || _pullInFlight != null) {
        // A pull or conversion owns the transport/files right now; stopping
        // the whole batch is safer than deleting another id while the link is
        // mutating the directory. Report the real reason instead of the
        // generic "nothing to clean" one when nothing was deleted.
        stopReason =
            _pullInFlight != null ||
                downloadingFileId == id ||
                _autoDownloadingFileId == id
            ? '当前有导出/下载任务，请稍后重试'
            : '正在准备播放文件，请稍后重试';
        break;
      }
      if (candidate.modified.isAfter(
        _now().subtract(WavCleanup.stalePartialMinimumAge),
      )) {
        continue;
      }
      final FileStat stat;
      try {
        stat = File(candidate.path).statSync();
      } catch (_) {
        // Vanished or unreadable: it is no longer the listed file.
        continue;
      }
      if (stat.type != FileSystemEntityType.file ||
          stat.size != candidate.bytes ||
          stat.modified != candidate.modified) {
        // A writer touched or replaced it after the listing; fail closed.
        continue;
      }
      try {
        File(candidate.path).deleteSync();
      } catch (error) {
        logAppError('部分文件清理失败 ${candidate.path}', error);
        failed.add(p.basename(candidate.path));
        continue;
      }
      deleted++;
      freedBytes += candidate.bytes;
    }

    if (deleted > 0) {
      _forceWavScanOnNextRefresh = true;
      await refreshLocalStorageUsage();
    }
    return WavCleanupOutcome(
      deleted: deleted,
      freedBytes: freedBytes,
      failed: failed,
      refusedReason: deleted == 0 && failed.isEmpty
          ? (stopReason ?? '没有可清理的未完成文件')
          : null,
    );
  }

  /// Whether [id] currently has a WAV conversion or download of its own.
  bool _partialCleanupBusyForId(int? id) {
    if (id == null) return false;
    if (downloadingFileId == id || _autoDownloadingFileId == id) return true;
    for (final path in _wavConversions.keys) {
      if (ExportCatalog.fileIdFromPath(path) == id) return true;
    }
    return false;
  }

  /// Controller-owned gates + filesystem re-proof for one candidate.
  ///
  /// Returns the refreshed candidate (with the exact proof just read) or a
  /// user-facing reason. Never deletes anything.
  Future<({WavCleanupCandidate? candidate, String? failure})>
  _verifyWavCandidateForDelete(WavCleanupCandidate candidate) async {
    final blocked = _wavCleanupBlockedReason(includeRunning: false);
    if (blocked != null) return (candidate: null, failure: blocked);
    // A long transcription can be running while the user starts a cleanup
    // from a stale preview; never unlink bytes that are being uploaded.
    final transcribing =
        _localTranscriptionBlockedReason(
          fileId: candidate.fileId,
          path: candidate.wavPath,
        ) ??
        _localTranscriptionBlockedReason(
          fileId: candidate.fileId,
          path: candidate.opusPath,
        );
    if (transcribing != null) {
      return (candidate: null, failure: transcribing);
    }
    if (_isRecordingAudioLocked(candidate.fileId, candidate.wavPath) ||
        _isRecordingAudioLocked(candidate.fileId, candidate.opusPath)) {
      return (candidate: null, failure: '录音正在使用');
    }
    if (playingPath == candidate.wavPath ||
        playingPath == candidate.opusPath ||
        playingFileId == candidate.fileId) {
      return (candidate: null, failure: '正在播放');
    }
    if (_offlineDeleteClaims.containsKey(candidate.fileId)) {
      return (candidate: null, failure: '设备端删除待确认，暂不清理');
    }
    final check = await WavCleanup.verifyCandidate(candidate);
    if (!check.passed) {
      return (candidate: null, failure: _wavSkipReasonText(check.skip!.reason));
    }
    // The WAV proof above only compares headers/sizes; it cannot see an
    // equal-length corrupted `.opus`. Keep the WAV when the bounded Opus probe
    // fails: the derived WAV is then the only locally readable copy.
    final verdict = await _probeOpusSamples(
      candidate.opusPath,
      fileId: candidate.fileId,
    );
    if (verdict != OpusSampleVerdict.ok) {
      return (candidate: null, failure: 'Opus 抽检失败，WAV 已保留');
    }
    // A claim can appear while the proof is being read; the WAV must survive
    // that window too. (This closes the verify window only — the unlink in
    // [executeWavCleanup] re-checks under [_withDeviceDeleteLock], which is
    // the only writer of the claim map.)
    if (_offlineDeleteClaims.containsKey(candidate.fileId)) {
      return (candidate: null, failure: '设备端删除待确认，暂不清理');
    }
    return (candidate: check.candidate, failure: null);
  }

  String _wavSkipReasonText(WavCleanupSkipReason reason) {
    switch (reason) {
      case WavCleanupSkipReason.blocked:
        return '当前状态不允许清理';
      case WavCleanupSkipReason.missingId:
      case WavCleanupSkipReason.missingOpus:
      case WavCleanupSkipReason.duplicateOpus:
      case WavCleanupSkipReason.duplicateWav:
        return '不是唯一的 WAV + Opus 组合';
      case WavCleanupSkipReason.notCatalogPath:
        return '不是当前本地录音路径';
      case WavCleanupSkipReason.opusEmpty:
      case WavCleanupSkipReason.opusNotFrameAligned:
      case WavCleanupSkipReason.opusIsOgg:
      case WavCleanupSkipReason.unreadable:
        return 'Opus 无法验证';
      case WavCleanupSkipReason.wavTooSmall:
      case WavCleanupSkipReason.wavHeaderMismatch:
        return 'WAV 头与 Opus 不匹配';
      case WavCleanupSkipReason.sizeMismatch:
        return 'WAV 与 Opus 大小不匹配';
      case WavCleanupSkipReason.opusNewerThanWav:
        return 'Opus 比 WAV 新';
      case WavCleanupSkipReason.recordingLocked:
        return '录音正在使用';
      case WavCleanupSkipReason.playing:
        return '正在播放';
      case WavCleanupSkipReason.changedWhileChecking:
        return '文件已变化';
      case WavCleanupSkipReason.deviceDeleteClaimed:
        return '设备端删除待确认，暂不清理';
    }
  }

  bool _autoTransferRunning = false;
  Completer<void>? _autoTransferDone;
  bool _autoTransferYieldRequested = false;

  /// A normal pass was cancelled because automatic transfer was turned off.
  /// Its `finally` must retry the pending finalize-tail claim as a claim-only
  /// pass instead of leaving it parked until the next inventory refresh.
  bool _autoTransferRestartForClaims = false;
  int? _autoDownloadingFileId;
  bool get autoTransferActive => _autoTransferRunning;
  int? get activeBleDownloadFileId =>
      downloadingFileId ?? _autoDownloadingFileId;
  bool get canDownloadOverBle =>
      connected &&
      !_liveProcessing &&
      !realtimeState.active &&
      downloadingFileId == null &&
      !_bleBatchDownloadRunning &&
      !_wavCleanupRunning &&
      !isWifiExportSession &&
      !isExporting &&
      !deviceTakeMayBeOpen &&
      phase != AppPhase.connecting &&
      (phase != AppPhase.busy || autoTransferActive);
  bool get blocksRecordingControl =>
      (phase == AppPhase.busy && !_autoTransferRunning) || _startRecordInFlight;

  /// True while the previous take's *transport* still owns the old stream.
  ///
  /// Covers the newest take whose status 0 arrived while its realtime stream
  /// is still active, and the short window where realtime is active but the
  /// status frame was lost. Local WAV conversion is deliberately excluded:
  /// it only reads the already-finished `.opus` and must never keep the user
  /// waiting 6–15 s before the next take can start.
  bool get _liveTransportFinalizing =>
      (_currentRecording?.finalizing ?? false) ||
      (!recording && !recordingPaused && realtimeState.active);

  /// Whether a start pressed in this window can wait for the previous
  /// transport instead of being refused. A take that is still open never
  /// reaches this gate (recording/paused is refused first), and a busy
  /// control channel is still handled by [blocksNewTake].
  bool get _canQueueStart => connected && !recording && !recordingPaused;

  /// Whether a start pressed right now would be queued behind the previous
  /// take's finishing live transport.
  ///
  /// While true, [recording]/[recordingPaused] stay false and no session or
  /// App take exists: only the `0x18/82 01` write is delayed.
  bool get startQueued => _startQueued;

  /// A queued start was just cancelled by the user. This is a short-lived
  /// presentation fact: the transport is still finalizing, so the normal
  /// subtitle says “正在保存” and the realtime final later overwrites
  /// [statusMessage]. UI surfaces read this flag first so the cancellation is
  /// visible even while those other states are true.
  bool get startCancelNotice => _startCancelNotice;

  /// Dismiss the cancellation notice early (banner close action).
  void clearStartCancelNotice() {
    _startCancelNoticeTimer?.cancel();
    _startCancelNoticeTimer = null;
    if (!_startCancelNotice) return;
    _startCancelNotice = false;
    notifyListeners();
  }

  /// A take is still being finalized even though the user cannot see a
  /// recording/paused state any more.
  ///
  /// Covers the local WAV conversion after a stop plus [_liveTransportFinalizing].
  /// Destructive operations (reset, delete, local mutation) still use this
  /// broad gate; only the "start a new take" gate uses the transport half.
  bool get _finalizingInProgress =>
      _finalizingRecordings.isNotEmpty || _liveTransportFinalizing;

  /// Fail-closed gate for a start that cannot even be queued.
  ///
  /// A live transport that is still finalizing is *not* a refusal while
  /// [_canQueueStart]: the press is remembered and the full checked start
  /// (probe included) runs when that transport ends. A finished take that is
  /// merely converting to WAV never blocks a new take either.
  bool get blocksNewTake =>
      blocksRecordingControl || (_liveTransportFinalizing && !_canQueueStart);

  /// The operation behind the current busy window, for menu-bar wording.
  ///
  /// Display-only and deliberately derived from existing structured facts
  /// (never from [statusMessage]/[errorMessage], so a raw exception string can
  /// never become a label). Priority: connecting → Wi‑Fi export → BLE download
  /// → device delete → time sync → save gate.
  ///
  /// The background auto transfer keeps `blocksRecordingControl` false and
  /// uses `_autoDownloadingFileId`, so it yields `null` even though the phase
  /// is `busy`: the menu stays usable and must not claim a save is happening.
  /// Do **not** reuse this as a gate for start/stop/delete/download.
  BusyKind? get busyKind {
    if (phase == AppPhase.connecting) return BusyKind.connecting;
    if (isWifiExportSession || isExporting) return BusyKind.exporting;
    if (bleBatchDownloadActive || downloadingFileId != null) {
      return BusyKind.downloading;
    }
    if (deletingDeviceFileIds.isNotEmpty) return BusyKind.deleting;
    if (_pendingDeviceAction?.kind == _DeviceActionKind.syncTime &&
        phase == AppPhase.busy) {
      return BusyKind.syncing;
    }
    if (blocksNewTake) return BusyKind.saving;
    return null;
  }

  /// The device page/menu start button. `deviceTakeMayBeOpen` is allowed on a
  /// live link: the start flow probes first, clears the unknown flag on a
  /// fresh "idle" answer, and refuses when the probe cannot confirm.
  ///
  /// A previous take's finishing transport does not disable this: the press
  /// is queued (see [startQueued]) and stays visible/clickable.
  bool get canStartRecording =>
      connected &&
      !recording &&
      !recordingPaused &&
      !blocksRecordingControl &&
      !_wifiExportBlocksRecording;

  /// Deliberately not gated on [connected]: `pauseRecord` only needs the
  /// device to own a live take, and a link drop clears `recording` anyway.
  bool get canPauseRecording => recording && !blocksRecordingControl;

  bool get canResumeRecording =>
      connected && recordingPaused && !blocksRecordingControl;

  /// A queued start is cancellable: [stopRecord] drops it without writing
  /// `0x18/82 00` (there is no take to end) and reports 「已取消自动开始」.
  /// Without this the only exits were the queue timeout and a disconnect.
  bool get canStopRecording =>
      connected &&
      (recording || recordingPaused || deviceTakeMayBeOpen || _startQueued) &&
      !blocksRecordingControl;

  /// Reset is destructive and must not race a save/finalize step, an
  /// unresolved device-side take, or the background auto transfer.
  bool get canResetDevice =>
      connected &&
      !_liveProcessing &&
      _finalizingRecordings.isEmpty &&
      !deviceTakeMayBeOpen &&
      !_autoTransferRunning &&
      !blocksRecordingControl;

  RealtimeStreamState realtimeState = const RealtimeStreamState();

  final OpusPcmDecoder _pcmTapDecoder = OpusPcmDecoder(outputSampleRate: 48000);
  final PcmTap _pcmTap = PcmTap();
  int _tapCalls = 0;

  /// Narrow 10 Hz live input level (48 kHz PCM16 mono, 100 ms windows).
  ///
  /// Deliberately a separate [ValueListenable] instead of `notifyListeners()`:
  /// one notify per window would rebuild every `context.watch` subtree (the
  /// library, the shell, the settings page) at 10 Hz. Same pattern as
  /// `playbackPosition`.
  final LiveLevelMeter _liveLevelMeter = LiveLevelMeter();

  /// Which active take the current level belongs to; only that take's
  /// transport end resets the meter.
  int? _liveLevelTakeToken;

  /// Local 「试音自检」 state machine. Lazily built the first time it is
  /// touched (it does no I/O), so it is available to the realtime state
  /// listener wired in the constructor.
  late final SelfTestRunner _selfTest = SelfTestRunner(
    start: _startRecordForSelfTest,
    stopTake: _stopSelfTestTake,
    cancelQueuedStart: _cancelQueuedSelfTestStart,
    onStartTimeout: _onSelfTestStartTimeout,
    meter: _liveLevelMeter,
  );

  bool _disposed = false;
  int liveSessionRevision = 0;
  String? _currentSessionId;
  final Map<String, _RecordingSession> _recordingSessions = {};
  final Map<String, TranscriptMetadata> _transcriptMetadata = {};
  final Map<String, RecordingTranslation> _recordingTranslations = {};
  final Set<String> _finalizingRecordings = {};

  /// Test seam for the split between "live transport still finalizing" and
  /// "finished take is only converting to WAV". No production caller marks a
  /// recording finalizing through this method.
  @visibleForTesting
  void debugSetRecordingFinalizing(String key, bool finalizing) {
    if (finalizing) {
      _finalizingRecordings.add(key);
    } else {
      _finalizingRecordings.remove(key);
    }
    notifyListeners();
  }

  /// Whether a trailing realtime notify is still scheduled. Test seam only;
  /// production never observes the timer.
  @visibleForTesting
  bool get debugRealtimeNotifyTimerPending => _realtimeNotifyTail != null;

  Completer<bool>? _encryptCompleter;
  AppPhase phase = AppPhase.idle;
  bool connected = false;
  List<ScannedDevice> devices = [];
  DeviceInfoModel? info;

  /// Device id that produced [info]. Null when [info] was assigned without an
  /// identifiable owner (tests/legacy paths), which keeps the null==null
  /// compatibility path of [infoForDevice].
  String? _infoDeviceId;
  List<OfflineFileEntry> files = [];

  /// Device-inventory lifecycle for the Files tab.
  ///
  /// Defaults to loaded so an app that never asked (offline/fixtures) shows
  /// the idle hint instead of a permanent spinner. A publishing run flips
  /// [deviceLibraryLoaded] to false; every terminal result flips it back.
  bool deviceLibraryLoaded = true;
  bool deviceLibraryLoadFailed = false;
  bool get deviceFilesLoading => !deviceLibraryLoaded;

  /// Local-export catalog lifecycle, mirroring the device flags.
  bool localLibraryLoaded = true;
  bool localLibraryLoadFailed = false;
  bool get localFilesLoading => !localLibraryLoaded;

  /// Monotonic counter for a user-triggered local list refresh that failed.
  ///
  /// Only [refreshLocalFiles] increments this, so a failed pull can be told
  /// apart from the startup/auto-transfer/batch preparation loads that also
  /// call `_loadLocalExports`. The Files tab snapshots it around the pull and
  /// shows「列表可能不是最新」when it changed and old rows are still listed.
  int localLibraryRefreshFailureSeq = 0;

  List<String> logs = [];
  String? statusMessage;
  String? errorMessage;
  bool recording = false;

  /// True between a pause and the next start/stop. The device is still holding
  /// the take open, so an explicit stop is still needed.
  ///
  /// Deliberately not gated on [connected]: if the link drops while paused the
  /// device still owns the open take. Treating it as "not paused" would let a
  /// menu/shortcut start command reconnect and open a second take, or mistake
  /// the resumed device file for a new App take.
  bool get recordingPaused =>
      !recording && (_currentRecording?.paused ?? false);

  /// Local press time of the current App-started take.
  ///
  /// This is the moment the user pressed start, before the idle probe and the
  /// BLE round-trip, so the menu bar can show an honest elapsed time even when
  /// the device file's `fileId` (device RTC, whole seconds) is a second or two
  /// later. Device-button starts have no App token and return null.
  DateTime? get activeTakeStartedAt => _appTake?.startedAt;

  /// Elapsed wall time of the current App-started take (local press clock).
  ///
  /// Null when no take was started by the App (device-button take) or after
  /// the take token is retired. The value is recomputed on every snapshot; the
  /// menu bar presenter owns the 1 Hz refresh timer and reads this getter
  /// through the snapshot.
  Duration? get activeTakeElapsed {
    final startedAt = _appTake?.startedAt;
    if (startedAt == null) return null;
    final elapsed = _now().difference(startedAt);
    return elapsed.isNegative ? Duration.zero : elapsed;
  }

  /// Device info only for the device it came from.
  ///
  /// `info` is the freshest packet and wins only when its owner matches;
  /// `lastKnownInfo` is the offline fallback under the same owner rule. A null
  /// [deviceId] matches an unowned model (direct test assignment), preserving
  /// the historical `info ?? lastKnownInfo` behaviour for identity-less tests.
  DeviceInfoModel? infoForDevice(String? deviceId) {
    if (info != null && _infoDeviceId == deviceId) return info;
    if (_lastKnownInfoDeviceId == deviceId) return lastKnownInfo;
    return null;
  }

  /// The device the current link/info belongs to.
  String? get _currentDeviceId => activeDevice?.id ?? lastKnownDevice?.id;

  /// Firmware string of the device this link/info belongs to (owner-scoped).
  ///
  /// An unidentified owner contributes nothing: a `device_info` packet that
  /// arrived before any device was known must not lend its version to the
  /// next device. Unknown reads as an empty string.
  String get currentFirmwareVersion => _firmwareVersionFor(_currentDeviceId);

  /// Passive compatibility explanation for the Device tab (online + offline).
  String? get firmwareCompatibilityNotice =>
      FirmwareCompat.passiveNotice(currentFirmwareVersion);

  /// One-line compatibility hint for the onboarding success step.
  String? get firmwareShortNotice =>
      FirmwareCompat.shortNotice(currentFirmwareVersion);

  String _firmwareVersionFor(String? deviceId) {
    if (deviceId == null) return '';
    return infoForDevice(deviceId)?.firmwareVersion ?? '';
  }

  /// Firmware clause for an error about [deviceId] (null = current owner).
  ///
  /// Connect passes the attempt target explicitly: its catch resets
  /// `activeDevice` to `lastKnownDevice`, and a failed *new* device must never
  /// borrow the previous device's firmware.
  String? _firmwareClauseFor({String? deviceId, bool includeUnknown = true}) =>
      FirmwareCompat.failureClause(
        _firmwareVersionFor(deviceId ?? _currentDeviceId),
        unknownClause: includeUnknown,
      );

  /// True when the current device may still hold an App-started take after a
  /// drop. Scoped by owner so a flag left on device A never blocks device B.
  bool get deviceTakeMayBeOpen =>
      _deviceTakeMayBeOpenDevices.contains(_currentDeviceId) ||
      _deviceTakeMayBeOpenDevices.contains(null);

  /// The last reset/sync result, but only while it still belongs to the
  /// current device. A late ACK for device A never appears on device B.
  String? get currentDeviceActionMessage {
    final message = _deviceActionMessage;
    if (message == null) return null;
    final owner = _deviceActionMessageDeviceId;
    if (owner != null && owner != _currentDeviceId) return null;
    return message;
  }

  /// Whether [currentDeviceActionMessage] is a failure (kept until dismissed
  /// or superseded by a new action).
  bool get currentDeviceActionFailed =>
      currentDeviceActionMessage != null && deviceActionFailed;

  /// Dismiss the scoped reset/sync banner.
  void clearDeviceActionMessage() {
    if (_deviceActionMessage == null && !deviceActionFailed) return;
    _clearDeviceActionState();
    notifyListeners();
  }

  /// Dismiss [errorMessage] only when it still equals the text that was shown.
  ///
  /// Prevents a stale banner close from hiding a newer unrelated error.
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }

  /// Shutdown may need a stop when a live take is known or an unresolved
  /// device-side take may still be open on the connected link.
  bool get shutdownMayNeedStop =>
      (_appTakeStarted &&
          (recording ||
              recordingPaused ||
              (deviceTakeMayBeOpen && connected))) ||
      (_appDeviceTakeOpenForCurrentDevice &&
          (recording || recordingPaused || connected));

  /// Clear the possibly-open take only for the current device (and any
  /// unknown-owner wildcard). A fresh proof for device B must not clear A's
  /// unresolved take.
  void _clearDeviceTakeMayBeOpenForCurrentDevice() {
    _deviceTakeMayBeOpenDevices.remove(_currentDeviceId);
    _deviceTakeMayBeOpenDevices.remove(null);
    // The same proof also ends this App's ownership of the current take.
    _appTakeStarted = false;
  }

  bool bound = false;
  ScannedDevice? activeDevice;

  /// Incremented for each shortcut invocation so AppShell can select Home.
  int shortcutNavigationRevision = 0;
  bool _recordingShortcutPending = false;
  bool _recordingShortcutConnecting = false;
  bool _recordingShortcutStarting = false;
  Timer? _recordingShortcutTimer;

  /// Monotonic generation of the pending shortcut request. Every new request
  /// and every clear bumps it so an old continuation can never act on the next
  /// request.
  int _recordingShortcutEpoch = 0;

  /// Connect attempt that claimed the pending request, plus the identity of
  /// the device that attempt is connecting.
  int? _recordingShortcutConnectEpoch;
  String? _recordingShortcutConnectDeviceId;
  String? _recordingShortcutConnectDeviceMac;

  /// Target recorder identity captured for the pending request (id or MAC).
  String? _recordingShortcutTargetId;
  String? _recordingShortcutTargetMac;
  bool _recordingShortcutTargetKnown = false;
  Timer? _scanTimeoutTimer;
  Timer? _boundReconnectTimer;
  int _boundReconnectAttempt = 0;
  bool get recordingShortcutPending => _recordingShortcutPending;

  /// Set right before a user-initiated disconnect() so the connection-state
  /// listener doesn't immediately try to auto-reconnect a bound device.
  bool _explicitDisconnect = false;

  /// Test view of [_explicitDisconnect]: an in-flight scan batch after a
  /// [forceDisconnect] must neither auto-connect nor clear the window.
  @visibleForTesting
  bool get explicitDisconnectForTesting => _explicitDisconnect;

  /// Generation counter for in-flight [startScan] attempts.
  ///
  /// Dart cannot cancel the future behind an `await _ble.startScan(...)`, and
  /// `stopScan()` only cuts its result stream. Each new scan entry and each
  /// [forceDisconnect] bump this epoch, so a superseded attempt's late
  /// continuation (error or success) can recognise it is stale and drop its
  /// state writes instead of overwriting the disconnect with a stale scan
  /// error. Deliberately separate from [_connectionEpoch], which gates link
  /// lifetimes, not scan attempts.
  int _scanEpoch = 0;

  /// Survives disconnect so the Device tab can still show a known/bound unit.
  ScannedDevice? lastKnownDevice;
  DeviceInfoModel? lastKnownInfo;
  String? _lastKnownInfoDeviceId;

  /// Multi-select for batch export.
  bool selecting = false;
  final Set<int> selectedFileIds = {};

  /// ECDH session established (needed to decrypt exports).
  bool encryptReady = false;

  /// Local exported paths (standard WAV when decryption succeeds).
  ///
  /// Production code must only write this through [_registerExportedPaths] /
  /// [_replaceExportedPaths], which rebuild [localPathsByFileId] from the same
  /// list. Assigning or adding in place would desynchronise the two and make
  /// [recordingView] fail closed for a real local copy.
  List<String> exportedPaths = [];

  /// Last live export path registered by `_onRealtimeState`; the 50 Hz stream
  /// must not rebuild the catalog/sort/map for a path already listed.
  String? _registeredLivePath;

  /// Cached on-disk size of [exportedPaths]; recomputed asynchronously after
  /// the list changes so the storage strip never blocks on I/O.
  int _localExportBytes = 0;
  int _localStorageUsageGeneration = 0;

  /// Exact path set the cached byte total was computed for, plus the live
  /// file's own last measured size. Together they allow a per-slice refresh to
  /// re-stat only the live file while its path set is unchanged.
  List<String>? _localExportBytesPaths;
  String? _liveStoragePath;
  int? _liveStorageLength;

  /// Number of synchronous file stat calls made by
  /// [refreshLocalStorageUsage].
  @visibleForTesting
  int get localStorageStatCountForTesting => _localStorageStatCount;
  int _localStorageStatCount = 0;

  int _syncStorageSize(String path) {
    _localStorageStatCount++;
    try {
      final stat = File(path).statSync();
      if (stat.type == FileSystemEntityType.file) return stat.size;
    } catch (error) {
      debugPrint('local storage size failed for $path: $error');
    }
    return 0;
  }

  /// In-flight `.opus → .wav` conversions, keyed by source path.
  ///
  /// One source path has at most one writer. A caller shares an entry only when
  /// its fresh-open epoch *and* take token match; everyone else waits for that
  /// entry's `settled` before starting its own conversion.
  final Map<String, _WavConversion> _wavConversions = {};

  /// Failure memory for background `.opus → .wav` conversions.
  ///
  /// Catalogue loading no longer pre-generates WAVs, so no production path
  /// currently passes `background: true`; the seam is kept for explicit
  /// callers and still remembers only failures for the exact bytes on disk.
  final Map<String, _FailedWavConversion> _failedBackgroundWavConversions = {};

  /// WAV inventory/reclaimable snapshot for the storage strip.
  WavStorageBreakdown _wavStorage = WavStorageBreakdown.empty;
  WavCleanupPlan? _wavCleanupPlan;
  DateTime? _lastWavStorageScanAt;

  /// True from the synchronous start of [executeWavCleanup] until it ends.
  /// Every local mutation, transfer and catalogue scan checks it.
  bool _wavCleanupRunning = false;

  /// Labels of WAVs the app deleted, re-applied to the surviving `.opus`.
  /// Loaded back from `exports/.wav-cleanup/<id>.json` only after the Opus
  /// fingerprint matches.
  final Map<int, String> _wavCleanupLabels = {};

  /// A one-shot user action (delete/cleanup) must refresh WAV stats even
  /// inside the throttle window.
  bool _forceWavScanOnNextRefresh = false;

  static const Duration wavStorageScanMinInterval = Duration(seconds: 10);

  /// Fresh-open epoch that produced each registered `<id>.wav`.
  ///
  /// A conversion may overwrite an existing WAV without quarantining it only
  /// when this map proves the file is this epoch's own output. Anything else
  /// under the same name is the previous take's (or an older process's) derived
  /// copy and is quarantined first — rename only, never delete.
  final Map<String, int> _wavArtifactEpochs = {};
  final Map<String, Duration> _localDurations = {};
  final Set<String> _durationLoads = {};

  /// fileId → local path after Wi‑Fi export.
  ///
  /// Authoritative local-copy index for [recordingView] / [localPathFor]: it
  /// is kept as the exact `{fileId: path}` projection of [exportedPaths] by
  /// [_registerExportedPaths], so a miss means "no local copy" and callers
  /// must not scan the list. Tests seeding [exportedPaths] by hand must seed
  /// this map the same way.
  final Map<int, String> localPathsByFileId = {};

  /// Device file currently being downloaded on demand over BLE.
  int? downloadingFileId;

  /// True while [downloadFileOverBle] owns the single-file pull.
  ///
  /// Kept separate from [downloadingFileId] so a cancel requested while the
  /// item is still preparing (yield/encrypt) cannot be swallowed by
  /// `BleFilePull.pullFile` resetting its own `_cancelled` flag.
  bool _manualPullActive = false;
  bool _manualPullCancelRequested = false;

  /// Ids whose user-requested download was cancelled in this process.
  ///
  /// The background auto transfer must not immediately re-pull them (its
  /// 200 ms retry would also re-lock the delete gate through
  /// `_autoDownloadingFileId`). This set is never an input to deletion, to a
  /// finalize-tail claim, or to `completeIds`; an explicit re-download, a
  /// reconnect, or the device inventory dropping the id clears it. A plain
  /// refresh does not.
  final Set<int> _userCancelledExportIds = <int>{};

  BleDownloadProgress? _bleDownloadProgress;

  /// Byte progress of the current manual/batch/auto pull, if any.
  BleDownloadProgress? get bleDownloadProgress => _bleDownloadProgress;

  /// Whether a user cancel action would interrupt a manual or batch pull.
  bool get canCancelBleDownload =>
      _manualPullActive || _bleBatchDownloadRunning;

  /// Serial batch download over BLE. Set synchronously before the first await
  /// so a second call can never queue a parallel pull.
  bool _bleBatchDownloadRunning = false;
  bool _bleBatchCancelRequested = false;
  BatchProgress? _batchProgress;

  /// Current batch progress, if any. Null outside a running batch.
  BatchProgress? get batchProgress => _batchProgress;

  /// True while [downloadFilesOverBle] owns the BLE pull.
  bool get bleBatchDownloadActive => _bleBatchDownloadRunning;

  /// True after the user asked to stop the batch; the current item still runs.
  bool get bleBatchDownloadCancelRequested => _bleBatchCancelRequested;

  /// path → last STT text for that local export.
  final Map<String, String> transcriptsByPath = {};

  /// fileId → STT text (device list + local).
  final Map<int, String> transcriptsByFileId = {};

  /// Local recording path → provider speaker id → custom display name.
  final Map<String, Map<String, String>> speakerAliasesByPath = {};

  /// Device file id → provider speaker id → custom display name.
  final Map<int, Map<String, String>> speakerAliasesByFileId = {};
  Future<void> _transcriptsLoaded = Future<void>.value();

  /// True when the startup transcript load could not read/adopt the stored
  /// file. The in-memory table still updates (the current run stays usable),
  /// but every write to disk is refused fail-closed by [_persistTranscripts]:
  /// saving would replace bytes this process never read. Destructive local
  /// operations that depend on the persisted path-keyed sidecars (WAV cleanup)
  /// refuse as well.
  bool _transcriptsLoadFailed = false;

  /// True while the startup transcript merge is still awaiting the store.
  ///
  /// Local deletions/renames/alias resets that happen inside this window
  /// record tombstones (and rename migrations) so the late merge cannot
  /// resurrect bytes the user already removed.
  bool _transcriptsLoadPending = false;
  final Set<String> _transcriptDeletedPaths = <String>{};
  final Set<int> _transcriptDeletedFileIds = <int>{};
  final Set<String> _transcriptDeletedMetadataKeys = <String>{};
  final Set<String> _transcriptDeletedTranslationKeys = <String>{};
  final Map<String, String> _transcriptRenames = <String, String>{};
  final Map<String, Set<String>> _transcriptDeletedAliasSpeakersByPath =
      <String, Set<String>>{};
  final Map<int, Set<String>> _transcriptDeletedAliasSpeakersByFileId =
      <int, Set<String>>{};

  void _tombstoneTranscriptFileId(int fileId) {
    if (!_transcriptsLoadPending) return;
    _transcriptDeletedFileIds.add(fileId);
    _transcriptDeletedMetadataKeys.add('file:$fileId');
    _transcriptDeletedTranslationKeys.add('file:$fileId');
  }

  void _tombstoneTranscriptPath(String path) {
    if (!_transcriptsLoadPending) return;
    _transcriptDeletedPaths.add(path);
    _transcriptDeletedMetadataKeys.add('path:$path');
    _transcriptDeletedTranslationKeys.add('path:$path');
    final key = _recordingKey(path: path);
    _transcriptDeletedMetadataKeys.add(key);
    _transcriptDeletedTranslationKeys.add(key);
    final id = fileIdFromPath(path);
    if (id != null) _tombstoneTranscriptFileId(id);
  }

  void _recordTranscriptRename(String oldPath, String newPath) {
    if (!_transcriptsLoadPending || oldPath == newPath) return;
    // Compose a chain (old → mid → new) so the merge follows every hop.
    final updated = <String, String>{};
    for (final entry in _transcriptRenames.entries) {
      updated[entry.key] = entry.value == oldPath ? newPath : entry.value;
    }
    updated[oldPath] = newPath;
    _transcriptRenames
      ..clear()
      ..addAll(updated);
    final oldBlocked = _transcriptDeletedAliasSpeakersByPath.remove(oldPath);
    if (oldBlocked != null && oldBlocked.isNotEmpty) {
      _transcriptDeletedAliasSpeakersByPath
          .putIfAbsent(newPath, () => <String>{})
          .addAll(oldBlocked);
    }
  }

  void _clearTranscriptLoadTombstones() {
    _transcriptDeletedPaths.clear();
    _transcriptDeletedFileIds.clear();
    _transcriptDeletedMetadataKeys.clear();
    _transcriptDeletedTranslationKeys.clear();
    _transcriptRenames.clear();
    _transcriptDeletedAliasSpeakersByPath.clear();
    _transcriptDeletedAliasSpeakersByFileId.clear();
  }

  /// Legacy expand id (device list no longer expands for playback).
  int? expandedFileId;

  String? playingPath;

  /// File id of the currently loaded local track (if parseable from path).
  int? playingFileId;
  bool isPlaying = false;

  /// Current playback position, mirrored into [playbackPosition].
  ///
  /// The setter is the single write path (stream ticks, seek, reset, stop) and
  /// keeps the narrow notifier in sync, so a direct field-style assignment in
  /// tests behaves like a real tick for the transport.
  Duration get position => _playbackPosition.value;
  set position(Duration value) {
    if (_disposed) return;
    _playbackPosition.value = value;
  }

  /// Position ticks for the transport only; see [_playbackPosition].
  ValueListenable<Duration> get playbackPosition => _playbackPosition;

  /// 10 Hz live input level of the current take (pre-DSP device input).
  ///
  /// Narrow signal: feeding PCM windows never calls [notifyListeners].
  ValueListenable<LiveLevel> get liveInputLevel => _liveLevelMeter;

  /// Local 「试音自检」 state; narrow signal like [liveInputLevel].
  ValueListenable<SelfTestState> get selfTestState => _selfTest.state;

  /// Starts the local self-test (an ordinary App take, see [SelfTestRunner]).
  Future<void> startSelfTest() async {
    if (_disposed) return;
    await _selfTest.start();
  }

  /// Cancels a running/queued self-test; only its own take is ever stopped.
  Future<void> cancelSelfTest() async {
    if (_disposed) return;
    await _selfTest.cancel();
  }

  Duration duration = Duration.zero;
  double playbackSpeed = 1.0;

  /// Available playback rates for the speed dropdown.
  static const List<double> playbackSpeeds = [
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    1.75,
    2.0,
  ];

  bool get hasLoadedTrack => playingPath != null;

  String get playingTitle {
    final path = playingPath;
    if (path == null) return '';
    return path.split('/').last;
  }

  double get playbackProgress {
    if (duration.inMilliseconds <= 0) return 0;
    return (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  }

  ExportProgress exportProgress = ExportProgress();

  /// Wi‑Fi export progress arrives once per WebSocket slice (~50 Hz) while a
  /// file transfers. Only the byte counters are progress; every phase, file,
  /// message, credential, saved-path or error change is an edge and must
  /// notify at once — a cancel or a phase switch may never wait for a window.
  /// Progress-only updates coalesce with the same 150 ms leading + trailing
  /// shape as the live stream, so the last tick is never dropped.
  static const Duration _wifiProgressNotifyInterval = Duration(
    milliseconds: 150,
  );
  DateTime? _lastWifiProgressNotifyAt;
  Timer? _wifiProgressNotifyTail;

  /// Whether a trailing Wi‑Fi progress notify is still scheduled. Test seam
  /// only; production never observes the timer.
  @visibleForTesting
  bool get debugWifiProgressNotifyTimerPending =>
      _wifiProgressNotifyTail != null;

  /// True once the controller has verified the transfer result.
  ///
  /// The service emits `done` with raw `savedPaths` before the controller has
  /// converted/validated them. Pages must show 「正在校验文件完整性…」 while
  /// this is false and only trust [wifiExportSavedPaths] once it is true.
  bool wifiExportVerified = false;

  /// Byte/duration-exact local paths from the last Wi‑Fi transfer.
  List<String> wifiExportSavedPaths = const [];

  /// Files from the last transfer that failed validation (never registered).
  List<String> wifiExportRejectedPaths = const [];

  bool get isExporting =>
      exportProgress.phase != ExportPhase.idle &&
      exportProgress.phase != ExportPhase.done &&
      exportProgress.phase != ExportPhase.error &&
      exportProgress.phase != ExportPhase.awaitJoin;

  /// SoftAP open succeeded; waiting for user to join network.
  bool get needsWifiJoin => exportProgress.phase == ExportPhase.awaitJoin;

  /// Any active Wi‑Fi export session (opening SoftAP → transfer → closing).
  /// Used to avoid yanking the user back to Scan when BLE drops mid-export.
  bool get isWifiExportSession {
    final p = exportProgress.phase;
    return p == ExportPhase.openingSoftAp ||
        p == ExportPhase.awaitJoin ||
        p == ExportPhase.connectingWs ||
        p == ExportPhase.transferring ||
        p == ExportPhase.closing;
  }

  /// Check whether a local interface joined the device's SoftAP subnet.
  /// This intentionally does not touch the device's WebSocket port.
  Future<bool> isOnSoftApNetwork() async {
    final ep = exportProgress.endpoint;
    if (ep == null) return false;
    return WifiExportService.isOnSoftApNetwork(ep);
  }

  int get adsSeen => _ble.adsSeen;

  void toggleSelecting() {
    selecting = !selecting;
    if (!selecting) selectedFileIds.clear();
    notifyListeners();
  }

  void toggleFileSelected(int fileId) {
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) return;
    if (selectedFileIds.contains(fileId)) {
      selectedFileIds.remove(fileId);
    } else {
      selectedFileIds.add(fileId);
    }
    notifyListeners();
  }

  void selectAllFiles() {
    selectedFileIds
      ..clear()
      ..addAll(
        files
            .where(
              (f) => !_isRecordingAudioLocked(f.fileId, localPathFor(f.fileId)),
            )
            .map((f) => f.fileId),
      );
    selecting = true;
    notifyListeners();
  }

  /// Enters selection mode with exactly [fileIds] selected.
  ///
  /// Used by the library's filtered "select all": the caller passes only the
  /// visible, unlocked ids, and previous selections are replaced.
  void selectFiles(Iterable<int> fileIds) {
    selecting = true;
    selectedFileIds
      ..clear()
      ..addAll(fileIds);
    notifyListeners();
  }

  void clearSelection() {
    selectedFileIds.clear();
    notifyListeners();
  }

  /// Select a single file and enter selection mode (for one-tap export).
  void selectOnly(int fileId) {
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) return;
    selecting = true;
    selectedFileIds
      ..clear()
      ..add(fileId);
    notifyListeners();
  }

  List<OfflineFileEntry> get selectedFiles =>
      files.where((f) => selectedFileIds.contains(f.fileId)).toList();

  /// Device files with no exact local copy.
  ///
  /// Uses the same exact rule as [hasLocalExportCopy] (a truncated `.opus`, an
  /// unparsable WAV stub and a raw `.opus.bin` all count as missing), so the
  /// Wi-Fi export target list and the single-row download action agree with the
  /// "已下载" marker and the delete confirmation.
  List<OfflineFileEntry> get unexportedFiles {
    _beginLocalFactsRead();
    return files.where((f) => !_hasExactLocalCopyEntry(f)).toList();
  }

  List<OfflineFileEntry> get selectedUnexportedFiles {
    _beginLocalFactsRead();
    return selectedFiles.where((f) => !_hasExactLocalCopyEntry(f)).toList();
  }

  Future<void> startScan() async {
    final preserveOutcome = _preserveOutcomeOnScan;
    _preserveOutcomeOnScan = false;
    // Reaching here means the user asked for a scan, or an automatic caller
    // that already verified `!_explicitDisconnect` (drop reconnect, ladder
    // timer, Wi-Fi export recovery — the cold-start path runs before any
    // disconnect can set it). A manual scan after an explicit disconnect is a
    // fresh "try now", so that window ends here: without the clear, the
    // `_explicitDisconnect` veto below would also kill this scan's own retry
    // ladder (R35). The flag's other meaning — "don't auto-reconnect what the
    // user just disconnected" — is exactly what the manual scan overrides.
    _explicitDisconnect = false;
    // This attempt owns the scan state until the next entry bumps the epoch.
    _scanEpoch++;
    final scanEpoch = _scanEpoch;
    bool superseded() => scanEpoch != _scanEpoch;
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _scanTimeoutTimer?.cancel();
    if (!preserveOutcome) {
      errorMessage = null;
      phase = AppPhase.scanning;
      statusMessage = '正在检查蓝牙…';
      notifyListeners();
    }
    try {
      final saved = bound ? lastKnownDevice : null;
      if (saved != null && await _ble.isD3200ConnectedToSystem(saved.id)) {
        if (superseded()) return;
        if (!preserveOutcome) {
          statusMessage = '正在恢复 ${saved.displayName} 的连接…';
          notifyListeners();
        }
        await connect(saved);
        if (superseded()) return;
        if (connected) return;

        // The restored link went stale while being adopted. Fall back to a
        // normal scan without leaving the failed direct-connect error visible.
        if (!preserveOutcome) {
          errorMessage = null;
          phase = AppPhase.scanning;
          statusMessage = '正在检查蓝牙…';
          notifyListeners();
        }
      }
      await _ble.startScan(timeout: _bleScanTimeout);
      if (superseded()) return;
      if (!preserveOutcome) {
        statusMessage = '正在扫描 soundcore Work（D3200）…';
        notifyListeners();
      }
      if (!connected && phase == AppPhase.scanning) {
        // FlutterBluePlus stops its native scan when the timeout elapses, but
        // startScan() returns as soon as scanning begins. Mirror that timeout
        // in controller state so the UI cannot remain stuck on a dead scan.
        _scanTimeoutTimer = Timer(_bleScanTimeout, () {
          if (!connected && phase == AppPhase.scanning) {
            unawaited(_finishTimedOutScan());
          }
        });
      }
    } catch (e) {
      // A superseded attempt (explicit disconnect or a newer scan) must not
      // cancel the newer owner's timeout timer, surface a scan error nobody
      // is waiting for, or re-arm the reconnect ladder.
      if (superseded()) return;
      _scanTimeoutTimer?.cancel();
      logAppError('BLE scan', e);
      if (!preserveOutcome) {
        errorMessage = bleErrorText(e);
        phase = AppPhase.idle;
        statusMessage = null;
      }
      // A failed scan start (BT off, permission denied, adapter unavailable)
      // used to end the ladder: the 30 s scan timeout is never armed and no
      // reconnect timer exists yet, so a bound device would wait for a manual
      // entry point forever. Re-arm the same ladder with its own retry text.
      _scheduleBoundReconnect(retryReason: '扫描启动失败');
      notifyListeners();
    }
  }

  Future<void> stopScan() async {
    // Stopping the scan is an explicit cancellation of a pending shortcut
    // request; its timer must not fire later.
    _finishRecordingShortcut();
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _scanTimeoutTimer?.cancel();
    await _ble.stopScan();
    if (!connected) phase = AppPhase.idle;
    statusMessage = devices.isEmpty && adsSeen > 0
        ? '已见 $adsSeen 台 BLE 设备，无匹配 D3200 — 请重启录音豆后重试'
        : null;
    notifyListeners();
  }

  Future<void> _finishTimedOutScan() async {
    if (_recordingShortcutPending && _recordingShortcutConnectEpoch == null) {
      _failRecordingShortcut('未在 30 秒内找到已绑定的录音豆，请靠近设备后重试');
    }
    await stopScan();
    _scheduleBoundReconnect();
  }

  bool get _canRetryBoundConnection =>
      bound &&
      lastKnownDevice != null &&
      !connected &&
      phase == AppPhase.idle &&
      !_ble.isConnecting &&
      // The user disconnected on purpose: no automatic path may scan or
      // connect the device back. Only an explicit entry point — a manual
      // scan/connect, which clears the flag — re-opens the ladder.
      !_explicitDisconnect &&
      !isWifiExportSession &&
      !isExporting &&
      !needsWifiJoin;

  void _onAdapterOn(bool on) {
    if (_disposed || !on) return;
    // Reuse the one fail-closed gate that already encodes the user's explicit
    // disconnect, busy export, Wi-Fi session, connect-in-flight and idle-phase
    // requirements. This path must never bypass `_explicitDisconnect`.
    if (!_canRetryBoundConnection) return;
    _resetBoundReconnectBackoff();
    unawaited(startScan());
  }

  void _scheduleBoundReconnect({String retryReason = '未找到已绑定设备'}) {
    // startScan awaits the BLE stack before this point; the controller can be
    // disposed in the meantime, and a timer must not outlive it.
    if (_disposed) return;
    if (!_canRetryBoundConnection || _boundReconnectTimer != null) return;
    final index = _boundReconnectAttempt < _boundReconnectDelays.length
        ? _boundReconnectAttempt
        : _boundReconnectDelays.length - 1;
    final delay = _boundReconnectDelays[index];
    _boundReconnectAttempt++;
    statusMessage = '$retryReason，${delay.inSeconds} 秒后自动重试…';
    notifyListeners();
    _boundReconnectTimer = Timer(delay, () {
      _boundReconnectTimer = null;
      if (_canRetryBoundConnection) {
        unawaited(startScan());
      }
    });
  }

  void _resetBoundReconnectBackoff() {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _boundReconnectAttempt = 0;
  }

  /// Restarts the bound-device reconnect ladder at its first (2 s) step.
  ///
  /// Only user entry points call this — opening or refreshing the scan sheet,
  /// picking a device there, and the menu scan / connect / start-recording
  /// rows. Each of them is an explicit "try now", so the following automatic
  /// retry must not inherit a 5 min wait. Automatic paths (the reconnect timer
  /// callback, cold start, Wi-Fi export recovery) must NOT call it: resetting
  /// inside [startScan] itself would pin the ladder at 2 s forever.
  void resetScanBackoff() => _resetBoundReconnectBackoff();

  /// Scope reset/sync feedback to the device being connected.
  ///
  /// Connecting to the same device keeps a reset success notice (the expected
  /// reboot/reconnect path); switching to another device drops A's pending
  /// action and message so a late A ACK can never appear under B. A device
  /// switch also drops A's finalize-tail claims and pending deletes: both are
  /// addressed by `fileId` alone, which is only unique per recorder.
  void _beginDeviceActionScope(String? targetId) {
    if (targetId != _currentDeviceId) {
      _retireAppTakeOnDeviceSwitch(targetId);
      _dropDeviceDeleteStateForOtherDevice(targetId);
    }
    if (_deviceActionMessage != null &&
        _deviceActionMessageDeviceId != targetId) {
      _clearDeviceActionState();
    }
    final pending = _pendingDeviceAction;
    if (pending != null &&
        (pending.deviceId != targetId ||
            pending.kind != _DeviceActionKind.reset)) {
      _pendingDeviceAction = null;
    }
  }

  /// Retires in-memory App take state when [connect] targets another recorder.
  ///
  /// A passive link drop keeps the old device's owner-scoped stop latch so a
  /// reconnect to that same recorder can still stop its open take. Switching
  /// to a different recorder is a hard boundary for the in-memory take: its
  /// journal row becomes interrupted, and its token/paused memo must never
  /// leak into the new device's device-key take or make exit send `00` there.
  void _retireAppTakeOnDeviceSwitch(String? targetId) {
    final previousId = _currentDeviceId;
    if (targetId == previousId) return;
    final take = _appTake;
    if (take != null) {
      _dropAppTake(
        reason: 'device switched to ${targetId ?? "-"}',
        phase: TakePhase.interrupted,
        fileId: take.fileId ?? _deviceReportedFileId,
      );
    }
    final memo = _pausedAppTakeMemo;
    if (memo != null) {
      _journalTake(
        token: memo.token,
        owner: TakeOwner.app,
        phase: TakePhase.interrupted,
        fileId: memo.fileId,
        startedAt: memo.startedAt,
        preStartIds: memo.preStartIds,
        fileIdWasPreExisting: memo.fileIdWasPreExisting,
        identityUnproven: memo.identityUnproven,
      );
      if (_takeToken == memo.token) {
        _rememberRetiredPreStartIds(memo.token, take: memo);
        _takeToken = null;
      }
      _pausedAppTakeMemo = null;
    }
    final token = _takeToken;
    if (token != null) {
      if (token > 0) {
        _finishOrphanToken(
          token,
          phase: TakePhase.interrupted,
          fileId: _deviceReportedFileId,
        );
      } else {
        _finishNonAppToken(token);
      }
    }
    _appTakeStarted = false;
    _resumeHint = null;
    _resumePendingTake = null;
    _restoredTake = null;
    _clearAttemptBackgroundSink();
  }

  /// Forget delete intents that belong to the recorder being left behind.
  ///
  /// The device file is never deleted from the new device and the local copy
  /// is kept; only the in-memory claim/candidate is dropped.
  void _dropDeviceDeleteStateForOtherDevice(String? targetId) {
    if (_offlineDeleteClaims.isEmpty &&
        _pendingDeviceDeletes.isEmpty &&
        _deviceDeleteStatuses.isEmpty) {
      return;
    }
    final droppedClaims = _offlineDeleteClaims.length;
    final droppedCandidates = _pendingDeviceDeletes.length;
    _offlineDeleteClaims.clear();
    _pendingDeviceDeletes.clear();
    // File ids are only unique per recorder, so a decision recorded for the
    // previous device must never be shown for the next one.
    _clearDeviceDeleteStatuses();
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteFlushTimer?.cancel();
    _deviceDeleteFlushTimer = null;
    _deviceDeleteRetryAttempts = 0;
    _deviceDeleteDirty = false;
    stderr.writeln(
      '[MicMode] drop $droppedClaims claim(s) and $droppedCandidates '
      'delete candidate(s): switching to device ${targetId ?? "-"}',
    );
    unawaited(_persistSettings());
  }

  void _clearDeviceActionState() {
    _deviceActionMessage = null;
    _deviceActionMessageDeviceId = null;
    deviceActionFailed = false;
  }

  _PendingDeviceAction _recordPendingDeviceAction(_DeviceActionKind kind) {
    final action = _PendingDeviceAction(
      kind: kind,
      deviceId: _currentDeviceId,
      epoch: _connectionEpoch,
      startedAt: _deleteClock.elapsed,
      allowDrop: kind == _DeviceActionKind.reset,
    );
    _pendingDeviceAction = action;
    return action;
  }

  /// Consume a reset/sync ACK only when it matches the action in flight.
  ///
  /// Both commands answer with an id-only ACK and no device identity, so the
  /// captured device + link epoch are the whole correlation. Reset additionally
  /// tolerates the expected reboot drop for a bounded window; sync never does.
  void _handleDeviceActionAck(_DeviceActionKind kind, bool success) {
    final pending = _pendingDeviceAction;
    if (pending == null || pending.kind != kind) return;
    if (pending.deviceId != _currentDeviceId) return;
    final elapsed = _deleteClock.elapsed - pending.startedAt;
    final dropWindowOpen =
        pending.allowDrop && elapsed <= _resetActionDropWindow;
    final accepted = kind == _DeviceActionKind.reset
        ? (connected && pending.epoch == _connectionEpoch) || dropWindowOpen
        : connected && pending.epoch == _connectionEpoch;
    if (!accepted) return;
    _pendingDeviceAction = null;
    _deviceActionMessage = switch (kind) {
      _DeviceActionKind.reset => success ? '设备已重置' : '重置失败',
      _DeviceActionKind.syncTime => success ? '时钟已同步' : '时钟同步失败',
    };
    _deviceActionMessageDeviceId = pending.deviceId ?? _currentDeviceId;
    deviceActionFailed = !success;
    notifyListeners();
  }

  /// Why a connect request must be refused, or null when it may proceed.
  ///
  /// Runs before any state change so a refused request never steals the
  /// active slot or flips the phase. `blocksRecordingControl` deliberately
  /// excludes the interruptible auto-transfer, so F1 keeps working.
  String? _connectBlockedReason(ScannedDevice? target) =>
      _connectBlockedReasonForId(target?.id);

  String? _connectBlockedReasonForId(String? targetId) {
    if (isWifiExportSession || isExporting) {
      return '正在导出录音，暂时无法连接设备';
    }
    if (blocksRecordingControl) {
      return '设备正忙，请稍后再试';
    }
    // A live take owns the current link. Switching or tearing it down while
    // recording would drop the active stream, so reconnect waits for stop.
    if (recording) {
      return '录音中不能连接设备，请先结束录音';
    }
    // A paused take is still open on the device. Switching to a different
    // device would abandon it; reconnecting the same device is allowed.
    if (recordingPaused && targetId != _currentDeviceId) {
      return '录音已暂停，请继续或结束当前录音';
    }
    return null;
  }

  /// Clears every per-link encryption artifact before a new link or after a
  /// teardown. A pending handshake settles `false` immediately so its callers
  /// never wait for the old link's timeout; the ECDH keypair is discarded so
  /// the next link derives a fresh one.
  void _resetEncryptSessionForNewLink() {
    encryptReady = false;
    final handshake = _encryptCompleter;
    if (handshake != null && !handshake.isCompleted) {
      handshake.complete(false);
    }
    _encryptCompleter = null;
    _encryptHandshakeEpoch = null;
    _encryptInFlight = null;
    _crypto.resetSession();
  }

  Future<void> connect(ScannedDevice d) async {
    // Single-flight: ignore extra taps while connecting (or BLE layer busy).
    if (phase == AppPhase.connecting || _ble.isConnecting) {
      statusMessage = '正在连接…';
      notifyListeners();
      return;
    }

    final blocked = _connectBlockedReason(d);
    if (blocked != null) {
      if (_recordingShortcutPending) {
        _failRecordingShortcut(blocked);
      } else {
        errorMessage = blocked;
        notifyListeners();
      }
      return;
    }

    // A user-initiated attempt that passed the refusal gate is a fresh
    // "try now": it ends the explicit-disconnect window, so a *failed* connect
    // can arm the bound-device reconnect ladder again. Automatic entry points
    // never reach this line with the flag set — the scan-batch auto-connect
    // bails out on it and `startScan` clears it at its own entry. Kept
    // synchronous and before the first `await` on purpose: a
    // `forceDisconnect()` that lands while the BLE connect is in flight must
    // stay the last write, so its teardown still wins.
    _explicitDisconnect = false;

    // Whether an old link is still open and must be torn down before the new
    // GATT connection. Captured synchronously before `connected` is cleared.
    final hadLink = connected || _ble.isConnected;

    // This chain owns the connect state until a teardown or a newer attempt
    // bumps the generation. Captured synchronously, before the first `await`,
    // so a `forceDisconnect()` that lands later is always the last write.
    final attemptEpoch = ++_connectAttemptEpoch;
    _activeConnectAttemptEpoch = attemptEpoch;

    // A queued start belongs to the link that was finishing the previous take;
    // the old transport's final must never flush `0x18/82 01` on the new link.
    // Kept after the refusal gate above: a rejected connect keeps the press.
    _clearQueuedStart();
    // Bind a pending recording shortcut to this attempt; an unrelated target
    // or a request owned by an older attempt is cleared instead of riding
    // along.
    _claimRecordingShortcutForConnect(attemptEpoch, d);

    // Every connect opens a fresh link, even when the previous one is still
    // connected: drop the old session/handshake and rotate the ECDH keypair.
    _resetEncryptSessionForNewLink();
    if (hadLink) {
      // The old link's queued writes and transport waits belong to the old
      // owner; invalidate them synchronously so nothing can cross over.
      _wire.failAll(StateError('连接已切换'));
      _liveStartGeneration++;
      _liveStartQueuedFileId = null;
      _liveStartQueuedToken = null;
      _liveStartInFlightFileId = null;
      _liveStartInFlightToken = null;
      _resumeHint = null;
      _pullTransportGeneration++;
      _blePull.cancel();
      _cancelPauseClaim();
      _takeLiveEvidenceEpoch = -1;
      _stopBatteryPoll();
      _finishFileListRun(_activeFileListRun, _FileListResult.disconnected);
      _clearAttemptBackgroundSink();
      _selfTest.onDisconnected();
      _liveLevelMeter.reset();
      _liveLevelTakeToken = null;
      _currentRecording?.finalizing = false;
    }

    _beginDeviceActionScope(d.id);
    _scanTimeoutTimer?.cancel();
    errorMessage = null;
    activeDevice = d;
    phase = AppPhase.connecting;
    statusMessage = '正在连接 ${d.displayName}…';
    connected = false;
    // Switching devices invalidates the current battery snapshot. The
    // owner-scoped `lastKnownInfo` may remain for an offline re-display.
    info = null;
    _infoDeviceId = null;
    // Only device_info received after this attempt may answer this device's
    // probe or become its battery snapshot.
    _acceptDeviceInfo = false;
    _deviceInfoRxBaseline = _ble.rxSeq;
    notifyListeners();
    try {
      if (hadLink) {
        if (realtimeState.active || realtimeState.fileId != null) {
          await _stopRealtimeBeforeDisconnect();
          if (attemptEpoch != _connectAttemptEpoch || _disposed) return;
        }
        await _ble.disconnect();
        if (attemptEpoch != _connectAttemptEpoch || _disposed) return;
      }
      // Start while the activity is visible. Android 12+ restricts launching a
      // foreground service after the app has already entered the background.
      await BackgroundSyncService.start();
      bool? shortcutResult;
      String? shortcutFailure;
      try {
        if (attemptEpoch != _connectAttemptEpoch) return;
        _wireBroken = false;
        await _ble.connect(d.id, serviceUuidHint: d.serviceUuid);
        // Retry after GATT is ready in case Android initially rejected the
        // connected-device service before Bluetooth permission settled.
        await BackgroundSyncService.start();
        if (attemptEpoch != _connectAttemptEpoch || _disposed) return;
        if (!_ble.isConnected) throw StateError('连接未能保持');
        connected = true;
        phase = AppPhase.ready;
        statusMessage = '已连接';
        lastKnownDevice = d;
        _acceptDeviceInfo = true;
        // D3200 treats the first successful GATT connection as ownership:
        // after connecting it stops discoverable advertising to other hosts
        // even when no separate bind command was sent. Persist that observed
        // device state so only this exact recorder is eligible for automatic
        // reconnection.
        bound = true;
        _scheduleDevicePersist();
        notifyListeners();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (_connectChainSuperseded(attemptEpoch)) return;
        await refreshInfo();
        if (_connectChainSuperseded(attemptEpoch)) return;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (_connectChainSuperseded(attemptEpoch)) return;
        // Automatic post-connect sync is housekeeping, not user feedback: no
        // 「时钟已同步」 banner and no pending action that could swallow a later
        // manual sync ACK.
        await syncTime(showFeedback: false);
        if (_connectChainSuperseded(attemptEpoch)) return;
        // ECDH encrypt handshake so file exports can be decrypted.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (_connectChainSuperseded(attemptEpoch)) return;
        await establishEncryptSession();
        if (_connectChainSuperseded(attemptEpoch)) return;
        shortcutResult = await _runPendingRecordingShortcutIfReady();
        if (_connectChainSuperseded(attemptEpoch)) return;
        if (shortcutResult == false) shortcutFailure = errorMessage;
        _startBatteryPoll();
        // Home may already be visible before an iOS connection completes, so
        // its initial tab refresh has already returned while disconnected.
        // Always request the device inventory once the GATT session is fully
        // ready. `coalesce: false` guarantees a generation that starts after
        // the link is ready instead of a stale pre-connect list.
        await _requestFileList('connected', coalesce: false);
        if (_connectChainSuperseded(attemptEpoch)) return;
        // If the bean is already recording, start BLE realtime pull
        // automatically.
        if (recording || info?.recording == true) {
          await _maybeStartAutoRealtime(reason: 'connected');
          if (_connectChainSuperseded(attemptEpoch)) return;
        }
        // Retry deletions whose acknowledgement was lost with the previous
        // connection (app quit / device out of range right after a session).
        if (!recording && info?.recording != true) {
          if (_connectChainSuperseded(attemptEpoch)) return;
          unawaited(_flushPendingDeviceDeletes());
        }
        if (_connectChainSuperseded(attemptEpoch)) return;
        if (shortcutResult == false) {
          statusMessage = '快捷录音未开始';
          errorMessage = shortcutFailure ?? '无法开始录音';
          notifyListeners();
        } else if (shortcutResult == true && recording) {
          statusMessage = '录音中';
          notifyListeners();
        }
      } catch (e) {
        // A teardown or a newer chain owns the state now: no stale error text,
        // no idle phase, no reconnect ladder from this attempt.
        if (attemptEpoch != _connectAttemptEpoch || _disposed) return;
        // Map to one actionable sentence; the raw exception is in the app log.
        logAppError('BLE connect', e);
        // The attempt target — not `_currentDeviceId` — supplies the firmware:
        // the next lines reset `activeDevice` to `lastKnownDevice`, and a
        // failed new device must never borrow the previous device's firmware.
        final connectionError = FirmwareCompat.appendClause(
          bleErrorText(e),
          _firmwareClauseFor(deviceId: d.id, includeUnknown: false),
        );
        errorMessage = connectionError;
        phase = AppPhase.idle;
        statusMessage = null;
        // Keep lastKnownDevice if we had one from a prior session.
        activeDevice = lastKnownDevice;
        connected = false;
        _acceptDeviceInfo = false;
        if (!_ble.isConnected) {
          await BackgroundSyncService.stop();
          if (attemptEpoch != _connectAttemptEpoch || _disposed) return;
        }
        _scheduleBoundReconnect();
        if (_recordingShortcutPending) {
          _failRecordingShortcut(connectionError);
        } else {
          notifyListeners();
        }
      }
    } finally {
      _releaseRecordingShortcutForConnect(attemptEpoch);
    }
  }

  /// Connects the candidate the native menu picked by id.
  ///
  /// Resolution order is the live scan list, then the active/last-known device
  /// (candidates can disappear from the list between menu render and click).
  /// A connected device or an in-flight attempt is a silent no-op; `connect()`
  /// keeps its own single-flight and bound-persistence behaviour.
  Future<void> connectDeviceById(String id) async {
    if (connected) return;
    if (phase == AppPhase.connecting || _ble.isConnecting) return;
    // Check the target id before resolution so an export/busy/paused refusal
    // wins over "not in scan results" and never writes a connect command.
    final blocked = _connectBlockedReasonForId(id);
    if (blocked != null) {
      errorMessage = blocked;
      notifyListeners();
      return;
    }
    ScannedDevice? match;
    for (final d in devices) {
      if (d.id == id) {
        match = d;
        break;
      }
    }
    if (match == null && activeDevice?.id == id) match = activeDevice;
    if (match == null && lastKnownDevice?.id == id) match = lastKnownDevice;
    if (match == null) {
      errorMessage = '设备已不在扫描结果中，请重新扫描';
      notifyListeners();
      return;
    }
    // The menu click is an explicit attempt: a failed connect must schedule its
    // first 2 s retry, not continue a ladder that reached 5 min while the
    // device was away. Unresolved/refused targets never reset.
    resetScanBackoff();
    await connect(match);
  }

  /// Connects the persisted bound device when it is not in the scan list.
  ///
  /// The native `连接 <deviceName>` menu item has a name but no id; resolving
  /// the id here keeps the menu usable while truly offline and avoids guessing
  /// an id from another advertising device.
  Future<void> connectBoundDevice() async {
    final saved = lastKnownDevice;
    if (saved == null) {
      errorMessage = '没有已保存的设备，请先扫描附近设备';
      notifyListeners();
      return;
    }
    await connectDeviceById(saved.id);
  }

  Future<void> disconnect() async {
    if (recording || recordingPaused) {
      errorMessage = '录音中不能断开连接，请先结束录音';
      notifyListeners();
      return;
    }
    if (deviceTakeMayBeOpen) {
      errorMessage = '设备可能仍在录音，请先结束录音再断开连接';
      notifyListeners();
      return;
    }
    await forceDisconnect();
  }

  /// Unconditional teardown for shutdown and other explicit force paths.
  /// User-facing callers must go through [disconnect] so the recording guard
  /// cannot be bypassed.
  Future<void> forceDisconnect() async {
    // An explicit teardown also cancels a start waiting behind the old take's
    // transport: the queued flush would otherwise run during the disconnect
    // window, while `_ble.isConnected` is still true, and open a new take the
    // user no longer asked for.
    _clearQueuedStart();
    _finishRecordingShortcut();
    _resumeHint = null;
    _discardStartAckGate(tornDown: true);
    _clearAppDeviceTakeOpen();
    _pausedAppTakeMemo = null;
    final tornDownTake = _appTake;
    if (tornDownTake != null && !tornDownTake.appStopRequested) {
      tornDownTake.interrupted = true;
      _journalTake(
        token: tornDownTake.token,
        owner: TakeOwner.app,
        phase: TakePhase.interrupted,
        fileId: tornDownTake.fileId ?? _deviceReportedFileId,
        startedAt: tornDownTake.startedAt,
        preStartIds: tornDownTake.preStartIds,
        fileIdWasPreExisting: tornDownTake.fileIdWasPreExisting,
        identityUnproven: tornDownTake.identityUnproven,
      );
    }
    _deviceReportedFileId = null;
    _clearTransportObservation(advanceEpoch: true);
    _disarmColdKick();
    _clearAppStopWait();
    _lastStoppedFileId = null;
    _lastStoppedPreStartIds = const <int>{};
    _clearAttemptBackgroundSink();
    _takeStatusNamedToken = null;
    _takeStatusNamedFileId = null;
    _explicitDisconnect = true;
    // An in-flight `startScan` cannot be cancelled; bumping the epoch makes
    // its late error/continuation a no-op instead of a stale scan error plus
    // a re-armed reconnect. The predicate above keeps every later
    // automatic path out while the disconnect stands.
    _scanEpoch++;
    _acceptDeviceInfo = false;
    _connectionEpoch++;
    // Invalidate the in-flight connect chain and handshake: their continuations
    // must neither publish `connected = true` nor restore `ready` after this
    // teardown. Completing the handshake immediately avoids leaving its callers
    // on the full timeout.
    _connectAttemptEpoch++;
    _activeConnectAttemptEpoch = null;
    _resetEncryptSessionForNewLink();
    _wire.failAll(StateError('连接已断开'));
    _liveStartGeneration++;
    _liveStartQueuedFileId = null;
    _liveStartQueuedToken = null;
    _liveStartInFlightFileId = null;
    _liveStartInFlightToken = null;
    _pullTransportGeneration++;
    _blePull.cancel();
    _cancelPauseClaim();
    _takeLiveEvidenceEpoch = -1;
    if (_pendingDeviceAction?.kind != _DeviceActionKind.reset) {
      _pendingDeviceAction = null;
    }
    _resetBoundReconnectBackoff();
    _scanTimeoutTimer?.cancel();
    _postBindFileRefreshTimer?.cancel();
    _stopBatteryPoll();
    await _wifi.cancel();
    await stopPlayback();
    if (info != null) {
      lastKnownInfo = info;
      _lastKnownInfoDeviceId = _infoDeviceId;
    }
    if (activeDevice != null) lastKnownDevice = activeDevice;
    // Flush/close the live export before the link goes away: the connection
    // listener's `_realtime.stop()` never runs on the shutdown path, because
    // `_quiesce()` sets phase=connecting first.
    await _stopRealtimeBeforeDisconnect();
    await _ble.disconnect();
    // `BleService.disconnect` only tears the GATT session down; a native scan
    // keeps running and its already-in-flight result batches still reach the
    // scan listener, whose `_tryAutoConnectBoundDevice` used to reconnect (and
    // thereby clear) the explicit-disconnect window this method just set.
    // `stopScan` also cancels the BLE layer's result subscription, so no late
    // batch can follow. It swallows stack errors and is a no-op when idle, and
    // it must not block this teardown, hence unawaited.
    unawaited(_ble.stopScan());
    // Keep lastKnownDevice / bound for offline Device tab; clear live session only.
    activeDevice = lastKnownDevice;
    info = null;
    _infoDeviceId = null;
    files = [];
    selectedFileIds.clear();
    selecting = false;
    recording = false;
    _recordWireStatus = 0;
    realtimeState = const RealtimeStreamState();
    _liveStoragePath = null;
    _liveStorageLength = null;
    _resetRealtimeNotifyThrottle();
    // An explicit teardown ends the self-test and the level signal even when
    // the link was already quiet.
    _selfTest.onDisconnected();
    _liveLevelMeter.reset();
    _liveLevelTakeToken = null;
    _currentRecording?.finalizing = false;
    encryptReady = false;
    _crypto.resetSession();
    phase = AppPhase.idle;
    statusMessage = null;
    connected = false;
    await BackgroundSyncService.stop();
    _scheduleDevicePersist();
    notifyListeners();
  }

  /// Finalizes the live BLE export before the link is torn down.
  ///
  /// Idempotent: concurrent callers share the same in-flight stop, and a
  /// completed stop simply runs again (a no-op once the stream detached). The
  /// finalize reason is `stop`, which is not a 1A0A `done`, so it can never
  /// queue a device delete.
  Future<void> _stopRealtimeBeforeDisconnect() {
    final inFlight = _realtimeStopInFlight;
    if (inFlight != null) return inFlight;
    late final Future<void> future;
    future = _realtime
        .stop()
        .then<void>((_) {})
        .catchError((Object error) {
          debugPrint('[Realtime] stop before disconnect failed: $error');
        })
        .whenComplete(() {
          if (identical(_realtimeStopInFlight, future)) {
            _realtimeStopInFlight = null;
          }
        });
    _realtimeStopInFlight = future;
    return future;
  }

  /// Menu/Device-page entry point: the recording guard lives in [disconnect]
  /// so both call sites share one message.
  Future<void> disconnectDevice() => disconnect();

  /// Display name for Device tab (live or last known).
  String get displayDeviceName =>
      activeDevice?.displayName ?? lastKnownDevice?.displayName ?? '设备';

  /// Snapshot used when offline.
  ScannedDevice? get displayDevice => activeDevice ?? lastKnownDevice;

  /// BLE `0x2E/0x01` ECDH handshake (Feishu `notifyEncryptFileData`).
  ///
  /// Single-flight: the handshake is session-scoped and the device must not see
  /// two overlapping `0x2E/01` writes. Every caller (connect, live start, auto
  /// transfer) shares the same result.
  Future<bool> establishEncryptSession({
    Duration timeout = const Duration(seconds: 12),
  }) {
    final existing = _encryptInFlight;
    if (existing != null) return existing;
    final future = _establishEncryptSessionOnce(timeout: timeout);
    _encryptInFlight = future;
    // `_establishEncryptSessionOnce` always completes with a bool, so this
    // bookkeeping future cannot surface an unhandled error.
    future.whenComplete(() {
      if (identical(_encryptInFlight, future)) _encryptInFlight = null;
    });
    return future;
  }

  Future<bool> _establishEncryptSessionOnce({required Duration timeout}) async {
    if (!_ble.isConnected) return false;
    if (encryptReady && _crypto.hasSession) return true;

    // The link generation this handshake belongs to. A handshake that settles
    // after a teardown or a drop must publish nothing.
    final handshakeEpoch = _connectAttemptEpoch;
    if (!_handshakeEpochCurrent(handshakeEpoch)) return false;

    final mac =
        activeDevice?.macAddress ??
        info?.boxMac ??
        activeDevice?.id ??
        'unknown';
    statusMessage = '正在准备设备…';
    phase = AppPhase.busy;
    notifyListeners();

    final completer = _encryptCompleter = Completer<bool>();
    _encryptHandshakeEpoch = handshakeEpoch;
    try {
      final pub = _crypto.ensureKeyPair();
      // Feishu stores MAC on EncryptMessageDispatch for session storage key.
      logs = [
        'ENCRYPT TX pub ${pub.length}B mac=$mac',
        ...logs,
      ].take(80).toList();
      await _writeWire(DeviceCommands.notifyEncryptPublicKey(pub));
      // The field may be cleared by a teardown while the write is in flight;
      // the local reference still resolves the handshake instead of throwing.
      final ok = await completer.future.timeout(timeout);
      if (!_handshakeSessionAlive(handshakeEpoch)) {
        // The link/epoch this handshake belonged to is gone. Publish nothing:
        // the drop path already reset encryptReady/phase and armed a scan.
        return false;
      }
      encryptReady = ok;
      statusMessage = ok ? '设备已就绪' : '设备准备失败，请重新连接';
      phase = AppPhase.ready;
      notifyListeners();
      return ok;
    } on TimeoutException {
      // A teardown, a newer connect attempt or dispose superseded this
      // handshake while the timeout fired: do not publish an error on a link
      // the controller no longer owns.
      if (!_handshakeEpochCurrent(handshakeEpoch)) return false;
      encryptReady = false;
      errorMessage = FirmwareCompat.appendClause(
        '设备准备超时，请重新连接',
        _firmwareClauseFor(includeUnknown: false),
      );
      statusMessage = '设备准备超时，请重新连接';
      _restoreReadyAfterHandshake(handshakeEpoch);
      notifyListeners();
      return false;
    } catch (e) {
      // A forced teardown fails the in-flight write synchronously; a newer
      // connect attempt abandons it the same way. Never surface that stale
      // failure as an error or notify after the link is gone / disposed.
      if (!_handshakeEpochCurrent(handshakeEpoch)) return false;
      logAppError('encrypt session', e);
      encryptReady = false;
      errorMessage = FirmwareCompat.appendClause(
        bleErrorText(e),
        _firmwareClauseFor(includeUnknown: false),
      );
      // The optimistic 「正在准备设备…」 label must not outlive the failure,
      // but a newer status from a concurrent packet/flow must win.
      if (statusMessage == '正在准备设备…') statusMessage = null;
      _restoreReadyAfterHandshake(handshakeEpoch);
      notifyListeners();
      return false;
    } finally {
      if (identical(_encryptCompleter, completer)) {
        _encryptCompleter = null;
        if (_encryptHandshakeEpoch == handshakeEpoch) {
          _encryptHandshakeEpoch = null;
        }
      }
    }
  }

  /// One serial BLE write through the shared [WireArbiter].
  ///
  /// Every write — controller command, delete, inventory, `1A/11` takeover and
  /// the streaming services' `1A/07` — uses this one strict FIFO, so queue
  /// order *is* wire order. There is no outer `.timeout` any more: the arbiter
  /// owns the deadline for every class (interactive 2 s, transport 5 s,
  /// streaming 10 s) and removes a frame whose deadline expires while it is
  /// still queued. A timeout on the wire tears the link down (see
  /// [_onWireFatal]): the platform write cannot be cancelled, so a later
  /// command must never be allowed to overlap it.
  ///
  /// [stillValid] is evaluated by the arbiter right before the platform write;
  /// a false result cancels the queued frame with [WireWriteCancelled] instead
  /// of writing it. That is how a superseded `1A/07`/`1A/11` is tombstoned.
  Future<void> _writeWire(
    List<int> frame, {
    WireClass wireClass = WireClass.transport,
    bool Function()? stillValid,
    void Function()? onWireStarted,
    void Function()? onWireCompleted,
  }) {
    if (_wireBroken || !_ble.isConnected) {
      return Future<void>.error(StateError('未连接'));
    }
    return _wire.write(
      frame,
      wireClass: wireClass,
      stillValid: stillValid,
      onWireStarted: onWireStarted,
      onWireCompleted: onWireCompleted,
    );
  }

  /// Streaming writer shared by the realtime stream, the offline pull and the
  /// Wi-Fi export service. Long transport writes still obey the same FIFO, so
  /// they can never overtake a control frame that was enqueued first.
  Future<void> _writeStreaming(List<int> frame) {
    if (_wireBroken || !_ble.isConnected) {
      return Future<void>.error(StateError('未连接'));
    }
    return _wire.write(frame, wireClass: WireClass.streaming);
  }

  Future<void> _writeStreamingGuarded(
    List<int> frame,
    bool Function() stillValid,
  ) {
    if (_wireBroken || !_ble.isConnected) {
      return Future<void>.error(StateError('未连接'));
    }
    return _wire.write(
      frame,
      wireClass: WireClass.streaming,
      stillValid: stillValid,
    );
  }

  /// A wire deadline expired or the arbiter otherwise declared the link dead.
  ///
  /// [WireArbiter] already failed every queued job. Mirroring the old
  /// `_writeWire` contract, drop the link so the still-pending platform write
  /// can never overlap the next command. `_wireBroken` is set synchronously so
  /// commands enqueued before the disconnect event fail fast.
  Future<void> _onWireFatal() async {
    _wireBroken = true;
    debugPrint('[Wire] write deadline exceeded — dropping link');
    try {
      await _ble.disconnect();
    } catch (error) {
      debugPrint('[Wire] disconnect after timeout failed: $error');
    }
  }

  Future<bool> _sendChecked(
    List<int> frame, {
    String? label,
    void Function()? onWireStarted,
    void Function()? onWireCompleted,
  }) async {
    if (!_ble.isConnected) {
      errorMessage = '未连接';
      notifyListeners();
      return false;
    }
    final previousStatus = statusMessage;
    if (_interactiveWriteDepth == 0) phase = AppPhase.busy;
    _interactiveWriteDepth++;
    if (label != null) statusMessage = label;
    notifyListeners();
    try {
      await _writeWire(
        frame,
        wireClass: WireClass.interactive,
        onWireStarted: onWireStarted,
        onWireCompleted: onWireCompleted,
      );
      // A command just went through — any earlier error (e.g. a stale
      // "未连接" from a command that raced a disconnect) is no longer true.
      errorMessage = null;
      return true;
    } on TimeoutException {
      if (label != null && statusMessage == label) {
        statusMessage = previousStatus;
      }
      errorMessage = '设备无响应，请重新连接';
      return false;
    } catch (e) {
      // Only roll back the optimistic label we set; a newer status from a
      // concurrent packet/flow must win.
      if (label != null && statusMessage == label) {
        statusMessage = previousStatus;
      }
      logAppError('wire write', e);
      errorMessage = bleErrorText(e);
      return false;
    } finally {
      _interactiveWriteDepth--;
      if (_interactiveWriteDepth <= 0) {
        _interactiveWriteDepth = 0;
        _releaseBusyIfIdle();
      }
      notifyListeners();
    }
  }

  /// Background command: never owns the interactive phase, status or error.
  ///
  /// Deliberately *not* queued behind user commands. The 15 s battery poll is
  /// the lowest-priority traffic on the link: if the device never answers it, a
  /// user's start/pause/stop must still reach the wire. The arbiter's
  /// [WireArbiter.tryBackground] only starts it when the wire is completely
  /// idle, uses the 1 s background deadline and never tears the link down.
  /// Dropped entirely while a user command, delete, pull or transfer owns the
  /// wire. A pending inventory run does *not* block it: the run is only
  /// waiting for pages to arrive, and a device_info query cannot be mistaken
  /// for one of them. Holding the poll for the whole run timeout is what used
  /// to starve the battery display (and every caller that shares this gate).
  Future<bool> _sendSilent(List<int> frame) async {
    if (!_ble.isConnected ||
        _wireBroken ||
        _interactiveWriteDepth > 0 ||
        _silentWriteInFlight ||
        _encryptInFlight != null ||
        _pullInFlight != null ||
        _autoTransferRunning ||
        _deviceDeleteFlushRunning ||
        _deviceDeleteConfirmationDepth > 0) {
      return false;
    }
    _silentWriteInFlight = true;
    try {
      return await _wire.tryBackground(frame);
    } finally {
      _silentWriteInFlight = false;
    }
  }

  /// Restore `ready`/`idle` only when no other owner still needs `busy`.
  ///
  /// Interactive writes, the auto transfer, a manual/auto delete confirmation
  /// and a download each own their own busy period; whichever finishes first
  /// must not release another owner's busy state.
  void _releaseBusyIfIdle() {
    if (_interactiveWriteDepth > 0 ||
        _autoTransferRunning ||
        downloadingFileId != null ||
        _bleBatchDownloadRunning ||
        _deviceDeleteConfirmationDepth > 0 ||
        phase == AppPhase.connecting ||
        _wifiPrepareToken != null ||
        // A pending resume owns busy only once `_wifiContinueBusyRun` is set;
        // `_wifiContinuePendingRun` alone keeps the phase at ready (recording
        // stays blocked through `_wifiExportBlocksRecording`), so an unrelated
        // write finishing during the early journal await must still restore
        // ready.
        _wifiContinueBusyRun != null ||
        isWifiExportSession ||
        isExporting ||
        needsWifiJoin ||
        _wifiResumeTransferRunning) {
      return;
    }
    phase = connected ? AppPhase.ready : AppPhase.idle;
  }

  Future<void> _send(List<int> frame, {String? label}) async {
    await _sendChecked(frame, label: label);
  }

  Future<void> refreshInfo({bool silent = false}) async {
    if (silent) {
      if (_interactiveWriteDepth > 0 || _silentWriteInFlight) return;
      // Armed before the write: a fast fake/device can answer inside the
      // write call, and that answer must still be treated as background.
      _silentDeviceInfoAwaiting = true;
      final sent = await _sendSilent(DeviceCommands.getDeviceInfo());
      if (!sent) _silentDeviceInfoAwaiting = false;
      return;
    }
    _silentDeviceInfoAwaiting = false;
    await _send(DeviceCommands.getDeviceInfo(), label: '正在获取设备信息…');
  }

  Timer? _batteryPollTimer;

  /// Poll device info while connected so mic/case battery stay fresh.
  /// Live 0x01/0x03 pushes are also handled, but many firmwares only update on query.
  void _startBatteryPoll() {
    _batteryPollTimer?.cancel();
    if (!connected) return;
    _batteryPollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!connected || !_ble.isConnected) return;
      if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
      if (isWifiExportSession || isExporting) return;
      unawaited(refreshInfo(silent: true));
    });
  }

  void _stopBatteryPoll() {
    _batteryPollTimer?.cancel();
    _batteryPollTimer = null;
  }

  /// Called when Device tab is shown — force a fresh battery snapshot.
  Future<void> refreshInfoOnDeviceTabEnter() async {
    if (!connected || !_ble.isConnected) return;
    if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
    if (isWifiExportSession || isExporting) return;
    await refreshInfo(silent: true);
  }

  /// Manual sync (default) shows scoped feedback; connect's automatic sync
  /// passes `showFeedback: false` and stays silent.
  Future<void> syncTime({bool showFeedback = true}) async {
    if (showFeedback) {
      _clearDeviceActionState();
      final action = _recordPendingDeviceAction(_DeviceActionKind.syncTime);
      final sent = await _sendChecked(
        DeviceCommands.syncTime(),
        label: '正在同步时钟…',
      );
      if (!sent && identical(_pendingDeviceAction, action)) {
        _pendingDeviceAction = null;
      }
      return;
    }
    // No pending action: a background ACK must never be shown to the user.
    await _send(DeviceCommands.syncTime());
  }

  /// Press "start". Returns true when `0x18/82 01` was sent, or when the press
  /// was accepted into [startQueued] behind the previous take's transport.
  Future<bool> startRecord() {
    // A new start supersedes the “已取消自动开始” notice; the user is clearly
    // asking for audio again. Do not clear it from the queued flush path: that
    // path is not a fresh user press.
    if (_startCancelNotice) clearStartCancelNotice();
    return _startRecordChecked();
  }

  /// The self-test's start: the same flow, tagged with its attempt id.
  ///
  /// The tag is what lets the controller inject the minted take token for
  /// *this* press only (a normal start never injects one), so a queued
  /// self-test that a normal start takes over can never adopt — and stop —
  /// the take the user just started.
  Future<bool> _startRecordForSelfTest(int attempt) async {
    if (_startCancelNotice) clearStartCancelNotice();
    try {
      return await _startRecordChecked(attempt);
    } finally {
      _cancelledSelfTestAttempts.remove(attempt);
    }
  }

  /// The self-test start window closed without a token: remember [attempt] so
  /// its late continuation cannot send `01`, mint a token, or start ASR.
  /// Attempt ids are monotonic; a newer retry never clears this marker.
  void _onSelfTestStartTimeout(int attempt) {
    _cancelledSelfTestAttempts.add(attempt);
    if (_startQueued && _startQueuedAttemptId == attempt) {
      _cancelQueuedSelfTestStart(attempt);
    }
  }

  /// Remembers a start pressed during the previous take's finishing transport.
  ///
  /// The queue is a delay only: it creates no session and no App take, and it
  /// never sends `0x18/82 01`. The full [_startRecordChecked] flow (including
  /// the idle probe) runs when the stream reports its final inactive state, so
  /// a take the device opened in the meantime is still refused.
  ///
  /// [selfTestAttemptId] is null for a normal press. The queue remembers which
  /// press it belongs to: a takeover must tell the self-test that its attempt
  /// was abandoned instead of letting it adopt the new take's token.
  bool _queueStartAfterPreviousTake(int? selfTestAttemptId) {
    if (_startQueued) {
      if (_startQueuedAttemptId == selfTestAttemptId) {
        // A repeated press must not extend the wait: the first request keeps
        // its own [startQueueTimeout] bound.
        notifyListeners();
        return true;
      }
      if (selfTestAttemptId != null) {
        // A self-test press never takes over a queued normal start.
        return false;
      }
      // A normal press takes the queue over from a queued self-test. That run
      // owns no take yet, so it ends as superseded without any stop.
      final abandoned = _startQueuedAttemptId;
      _startQueuedAttemptId = null;
      if (abandoned != null && !_disposed) {
        _selfTest.onAttemptAbandoned(abandoned);
      }
      _startQueueTimer?.cancel();
      _startQueueTimer = null;
      _startQueued = false;
    }
    _startQueued = true;
    _startQueuedAttemptId = selfTestAttemptId;
    _startQueueTimer?.cancel();
    _startQueueTimer = Timer(startQueueTimeout, () {
      _startQueueTimer = null;
      if (!_startQueued) return;
      final abandoned = _startQueuedAttemptId;
      _startQueuedAttemptId = null;
      _startQueued = false;
      if (abandoned != null && !_disposed) {
        _selfTest.onAttemptAbandoned(abandoned);
      }
      statusMessage = '自动开始已取消';
      errorMessage = '上一段录音保存超时，请稍后再开始';
      notifyListeners();
    });
    statusMessage = '正在保存上一段，将自动开始…';
    errorMessage = null;
    notifyListeners();
    return true;
  }

  /// Drops a queued start without touching the current take.
  void _clearQueuedStart() {
    _startQueueTimer?.cancel();
    _startQueueTimer = null;
    _startQueued = false;
    final abandoned = _startQueuedAttemptId;
    _startQueuedAttemptId = null;
    if (abandoned != null && !_disposed) {
      _selfTest.onAttemptAbandoned(abandoned);
    }
  }

  /// Runs the queued start once the previous live transport is gone.
  ///
  /// Deferred through [Timer.run]: [_onRealtimeState] runs synchronously in
  /// the realtime stream's listener, and the start flow (settings awaits,
  /// device probe, BLE writes) must never re-enter it.
  void _scheduleQueuedStartFlush() {
    if (!_startQueued || _startQueueFlushScheduled || _disposed) return;
    _startQueueFlushScheduled = true;
    Timer.run(() async {
      _startQueueFlushScheduled = false;
      if (_disposed || !_startQueued) return;
      // An explicit teardown or a dropped link is not a window to wait in:
      // `forceDisconnect` clears the queue at entry, but a link that vanishes
      // on its own may reach this timer first.
      if (!connected || _explicitDisconnect) {
        _clearQueuedStart();
        return;
      }
      // A still-finalizing transport is a newer window; its own inactive edge
      // schedules the next attempt.
      if (_liveTransportFinalizing) return;
      // The realtime final that released this queue may also have armed the
      // previous take's auto-delete pass for `deviceDeleteFlushDelay` later.
      // Let that pass decide before the start below clears its candidate.
      await _awaitDueDeviceDeleteFlush();
      if (_disposed || !_startQueued) return;
      if (!connected || _explicitDisconnect) {
        _clearQueuedStart();
        return;
      }
      if (_liveTransportFinalizing) return;
      // Detach the queue's attempt before clearing it: the flush is the one
      // path where a queued press continues, so it must never be reported as
      // abandoned. Everything else that drops the queue (stop, takeover,
      // disconnect, timeout) abandons it through [_clearQueuedStart].
      final attempt = _startQueuedAttemptId;
      _startQueuedAttemptId = null;
      _clearQueuedStart();
      statusMessage = '正在开始录音…';
      notifyListeners();
      unawaited(
        _startRecordChecked(attempt).then((ok) {
          if (!ok && attempt != null && !_disposed) {
            _selfTest.onStartFailed(attempt);
          }
        }),
      );
    });
  }

  Future<bool> _startRecordChecked([int? selfTestAttemptId]) async {
    if (_startRecordInFlight) return false;
    _startRecordInFlight = true;
    var started = false;
    try {
      started = await _startRecordCheckedInner(selfTestAttemptId);
      return started;
    } finally {
      _startRecordInFlight = false;
      // Any early return/failure before a take is committed may have swallowed
      // a delete reschedule while the start window was open (including a
      // self-test cancelled during settings load or after `01`). Re-arm it
      // once both start-in-flight flags are down.
      if (!started && !_disposed) {
        _resumeAutoDeletesAfterStartAbort();
      }
    }
  }

  Future<bool> _startRecordCheckedInner([int? selfTestAttemptId]) async {
    bool selfTestCancelled() => _selfTestAttemptCancelled(selfTestAttemptId);
    await _settingsLoaded;
    if (_disposed) return false;
    if (selfTestCancelled()) return false;
    await _yieldAutoTransfer();
    // An explicit teardown that started while this flow was awaiting must not
    // be overtaken by the probe/write below.
    if (_disposed || _explicitDisconnect) return false;
    if (selfTestCancelled()) return false;
    if (_wifiExportBlocksRecording) {
      statusMessage = '正在导出录音';
      errorMessage = '正在导出录音，暂时无法开始新的录音';
      notifyListeners();
      return false;
    }
    // I1: never start a second take on top of a running/paused one.
    if (recording || recordingPaused) {
      statusMessage = '设备已在录音';
      errorMessage = '设备已在录音，请先在设备上结束当前录音';
      notifyListeners();
      return false;
    }
    // A previous take may still own the live transport (status 0 arrived while
    // its realtime stream is alive, or the status frame was lost). On a live
    // link that press is queued instead of refused: the parked request runs
    // this whole flow (probe included) once the transport is gone. Offline or
    // on a dead link there is nothing to wait for, so the old refusal stands.
    if (_liveTransportFinalizing) {
      if (_canQueueStart) {
        return _queueStartAfterPreviousTake(selfTestAttemptId);
      }
      statusMessage = '录音正在保存';
      errorMessage = '上一段录音正在保存，请稍后再开始';
      notifyListeners();
      return false;
    }
    // This start satisfies any queued request: the queue only defers the
    // command, it never owns a second one.
    _clearQueuedStart();
    // Local clock saved before the probe so the §2.3 fileId timestamp gate can
    // never reject a file the device created a moment later.
    final startedAt = _now();
    // The start window opens before the idle probe: while the probe, drain,
    // journal or `01` is in flight the device may already belong to this new
    // take. Only the bounded pre-start drain may write deletes here; every
    // other concurrent delete pass is held fail-closed.
    _takeStartInProgress = true;
    try {
      // Probe once more right before starting: a take the user started on the
      // device (or another host) is not ours to delete.
      final deviceRecording = await _probeDeviceRecording();
      if (_disposed) return false;
      if (selfTestCancelled()) {
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      if (deviceRecording == true) {
        statusMessage = '设备已在录音';
        errorMessage = '设备已在录音，请先在设备上结束当前录音';
        notifyListeners();
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      // Fail closed only when an earlier App take may still be open on this
      // device: an unanswered probe is not proof that a second take is safe.
      if (deviceRecording == null && deviceTakeMayBeOpen) {
        statusMessage = '无法确认设备录音状态';
        errorMessage = '设备可能仍在录音，请重新连接或先在设备上结束录音';
        notifyListeners();
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      // §2.2.5: a new take never inherits the previous take's delete intent.
      //
      // Before the session token is reset, give a still-pending candidate a
      // bounded chance to finish on a device the probe just proved idle. A
      // manual start used to drop every candidate here, so a deletion the
      // finished take had already scheduled was silently skipped. The drain
      // only *uses* the existing guards (policy + fresh manifest + local-copy
      // checks); it never relaxes one.

      // Snapshot the idle evidence right after the probe. The delete drain and
      // the journal flush are the two awaits between `01` and this proof; a
      // device-key take (or a resumed device transport) that appears in either
      // window must never receive our start command on top of it.
      final idleEpoch = _connectionEpoch;
      final idleDeviceId = _currentDeviceId;
      final idleReportedFileId = _deviceReportedFileId;
      final idleTakeMayBeOpen = deviceTakeMayBeOpen;
      final takeStartWindow = deviceRecording == false;
      if (takeStartWindow) {
        // A drain failure must never block the microphone; it only means the
        // candidates are left for the post-take flush / retirement.
        try {
          await _drainPendingDeviceDeletesBeforeStart(deviceDeletePreStartWait);
        } catch (error) {
          stderr.writeln('[MicMode] pre-start delete drain failed: $error');
        }
        if (_disposed) return false;
        if (selfTestCancelled()) {
          _resumeAutoDeletesAfterStartAbort();
          return false;
        }
        if (_abortIfStartLostIdle(
          startedAt: startedAt,
          preStartIds: files.map((entry) => entry.fileId).toSet(),
          idleEpoch: idleEpoch,
          idleDeviceId: idleDeviceId,
          idleReportedFileId: idleReportedFileId,
          idleTakeMayBeOpen: idleTakeMayBeOpen,
        )) {
          return false;
        }
      }
      await _resetDeviceDeleteSession();
      if (selfTestCancelled()) {
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      final preStartIds = <int>{
        ...files.map((entry) => entry.fileId),
        // A take that finalized without a new token covered only part of its
        // pre-start inventory; the next take must still treat those ids as
        // pre-start.
        ..._lastStoppedPreStartIds,
      };
      // Write-ahead: if the process dies between this write and the live
      // session, the restart sees a `preparing` identity that can never be
      // resumed (fail closed). It carries no usable token.
      await _journalTakeNow(
        token: 0,
        owner: TakeOwner.app,
        phase: TakePhase.preparing,
        startedAt: startedAt,
        preStartIds: preStartIds,
      );
      // The preparing flush is the last await before `01`; re-check the same
      // idle evidence after it instead of trusting the one captured before it.
      if (_abortIfStartLostIdle(
        startedAt: startedAt,
        preStartIds: preStartIds,
        idleEpoch: idleEpoch,
        idleDeviceId: idleDeviceId,
        idleReportedFileId: idleReportedFileId,
        idleTakeMayBeOpen: idleTakeMayBeOpen,
      )) {
        return false;
      }
      if (selfTestCancelled()) {
        _journalTake(
          token: 0,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: startedAt,
          preStartIds: preStartIds,
        );
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      // Pin the receive-order boundary immediately before 0x18/82 goes out: any
      // device_info received earlier belongs to the idle state before this take.
      _sampleTakeBaseline();
      final gate = _openStartAckGate(isResume: false);
      final sent = await _sendChecked(
        DeviceCommands.startRecord(),
        label: '正在开始录音…',
        onWireStarted: () => gate.wireStarted = true,
      );
      if (!sent) {
        // The start never happened: the preparation is not a take identity.
        _journalTake(
          token: 0,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: startedAt,
          preStartIds: preStartIds,
        );
        // If the frame was already on the wire when a passive link drop
        // abandoned the wait, the device may still have started the take.
        _preserveUncertainAppStartOnWire(gate, sent: false);
        // The drain cancelled the settle/retry timers, so re-arm them
        // explicitly; a failed start keeps every candidate.
        _resumeAutoDeletesAfterStartAbort();
        // Frames deferred while `01` was in flight are not App-owned after a
        // failed write; replay them as device/background frames.
        _closeStartAckGateAndReplay(gate);
        return false;
      }
      if (!_startAckGateLive(gate)) {
        // A teardown or passive link drop superseded this start while `01` was
        // on the wire: never register a take or revive recording from it.
        // Unless this was an explicit teardown, keep the device-side latch so
        // exit/stop can still send `00` when that recorder is reachable.
        _preserveUncertainAppStartOnWire(gate, sent: true);
        _journalTake(
          token: 0,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: startedAt,
          preStartIds: preStartIds,
        );
        _resumeAutoDeletesAfterStartAbort();
        if (identical(_startAckGate, gate)) _discardStartAckGate();
        return false;
      }
      // Record that this take is App-owned before any status frame can arrive.
      _appTakeStarted = true;
      _markAppDeviceTakeOpen(deviceId: gate.deviceId);
      _pausedAppTakeMemo = null;
      // This successful `01` is the new take's transport generation: a list
      // request that was already in flight for the previous take keeps its old
      // stamp and may not rewrite this take's duration. The bump happens here,
      // after `_sendChecked` returned true, so a failed write never clears the
      // previous take's observation.
      _transportReportEpoch++;
      // Every successful App start mints a fresh take identity, even when the
      // probe timed out and no `_AppTake` (delete token) is created. The
      // realtime stream uses it to keep this take's bytes apart from a reused
      // file id.
      final takeToken = _mintTakeToken();
      _takeToken = takeToken;
      _resumeHint = null;
      _restoredTake = null;
      // A new take is a hard boundary: any previous non-terminal App identity
      // is superseded and can never be resumed or used as delete proof.
      _takeIdentity.supersedeOtherAppTakes(exceptToken: takeToken);
      _journalTake(
        token: takeToken,
        owner: TakeOwner.app,
        phase: TakePhase.starting,
        startedAt: startedAt,
        preStartIds: preStartIds,
      );
      // Only a confirmed-idle device gets an App take. A failed/timed-out probe
      // still starts (never block the user) but marks the take unverifiable.
      _appTake = deviceRecording == false
          ? _AppTake(
              startedAt: startedAt,
              preStartIds: preStartIds,
              token: takeToken,
            )
          : null;
      // A new take supersedes any still-pending stop fallback, the previous
      // take's cold-start arm, its last stopped file and any App-stop wait.
      _stopFallbackGeneration++;
      _disarmColdKick();
      _lastStoppedFileId = null;
      _clearAppStopWait();
      // This take's pre-start inventory is evidence for any later device take
      // that replaces it: the arm is one-shot, the ledger is not.
      _setColdTakePreStartIds(takeToken, preStartIds);
      // `01` is out: a candidate whose `1A/10` never went out can no longer be
      // proven to belong to the previous take (the device may reuse the id),
      // so it is retired fail closed. A written candidate keeps its
      // confirmation across the new take and is resolved by the next pass.
      _retireUnwrittenDeleteCandidatesForNewTake();
      // Optimistic; device will confirm via 0x18/0x82 or 1A06.
      _applyRecordStatus(1, source: 'app_start');
      if (selfTestCancelled()) {
        // The timed-out self-test already failed: keep the take identity
        // fail-closed (never auto-deletable), stop the device take right away,
        // and neither inject its token nor start an ASR session.
        final cancelledTake = _appTake;
        if (cancelledTake != null) {
          cancelledTake.identityUnproven = true;
        }
        _discardStartAckGate();
        await stopRecord();
        return false;
      }
      // Replay ACKs/announcements deferred while `01` was on the wire against
      // the App identity registered above (1A06 binds the file and starts the
      // live stream; a bare status-1 is a no-op after app_start).
      _closeStartAckGateAndReplay(gate);
      // The take is fully registered now (its own take boundary has already
      // fired), so the self-test can adopt this token for its own attempt.
      // A normal start (`selfTestAttemptId == null`) injects nothing.
      if (selfTestAttemptId != null) {
        _selfTest.onTakeToken(takeToken, attempt: selfTestAttemptId);
      }
      // 实时转写会话跟随本次 take 开启（fire-and-forget，绝不阻塞录音）。
      _notifyAsrTakeStart(takeToken);
      return true;
    } finally {
      _takeStartInProgress = false;
    }
  }

  /// Re-arms auto-delete after a start attempt early-returned while its
  /// `_takeStartInProgress` window was open and swallowed delete triggers.
  void _resumeAutoDeletesAfterStartAbort() {
    _deviceDeleteRetryAttempts = 0;
    if (_pendingDeviceDeletes.isNotEmpty) _scheduleDeviceDeleteFlush();
  }

  /// Re-checks the idle evidence captured right after the start probe.
  ///
  /// The initial probe, the delete drain and the `preparing` journal flush are
  /// separated by awaits. Only the probe actually proved the device idle, so a
  /// take (or a teardown/link change) that appears in either window must abort
  /// the start instead of receiving `0x18/82 01` on top of it. The cleanup is
  /// exactly the failed-`01` path: the preparation never became a take and a
  /// still-pending delete candidate keeps its retry ladder.
  ///
  /// Returns true when the start was aborted.
  bool _abortIfStartLostIdle({
    required DateTime startedAt,
    required Set<int> preStartIds,
    required int idleEpoch,
    required String? idleDeviceId,
    required int? idleReportedFileId,
    required bool idleTakeMayBeOpen,
  }) {
    final deviceBusy =
        recording ||
        recordingPaused ||
        realtimeState.active ||
        _liveTransportFinalizing;
    final wifiExportBlocked = _wifiExportBlocksRecording;
    final lostIdle =
        _disposed ||
        _explicitDisconnect ||
        !connected ||
        !_ble.isConnected ||
        _connectionEpoch != idleEpoch ||
        _currentDeviceId != idleDeviceId ||
        _deviceReportedFileId != idleReportedFileId ||
        (!idleTakeMayBeOpen && deviceTakeMayBeOpen);
    if (!deviceBusy && !wifiExportBlocked && !lostIdle) return false;
    _journalTake(
      token: 0,
      owner: TakeOwner.app,
      phase: TakePhase.superseded,
      startedAt: startedAt,
      preStartIds: preStartIds,
    );
    _deviceDeleteRetryAttempts = 0;
    if (_pendingDeviceDeletes.isNotEmpty) _scheduleDeviceDeleteFlush();
    if (!_disposed) {
      if (deviceBusy) {
        statusMessage = '设备已在录音';
        errorMessage = '设备已在录音，请先在设备上结束当前录音';
      } else if (wifiExportBlocked) {
        statusMessage = '正在导出录音';
        errorMessage = '正在导出录音，暂时无法开始新的录音';
      } else {
        statusMessage = '无法确认设备空闲，请重试';
        errorMessage = '设备可能已在录音，请稍后重试';
      }
      notifyListeners();
    }
    stderr.writeln(
      '[MicMode] start aborted before 01: '
      '${deviceBusy ? "device busy" : wifiExportBlocked ? "wifi export" : "idle proof lost"}',
    );
    return true;
  }

  /// Monotonic, process-local take identity.
  ///
  /// Wall-clock milliseconds are the natural base (they keep logs readable and
  /// distinct across takes), but a clock rollback must never reuse an id: the
  /// previous value and the persisted `lastIssuedToken` are the lower bounds.
  int _mintTakeToken() {
    // A new App take owns the stream from here on: any background sink this
    // controller remembered for the previous attempt is no longer current.
    _clearAttemptBackgroundSink();
    final candidate = _now().millisecondsSinceEpoch;
    final floor = _takeIdentity.lastIssuedToken;
    final lower = floor > _lastTakeToken ? floor : _lastTakeToken;
    _lastTakeToken = candidate > lower ? candidate : lower + 1;
    _takeIdentity.noteIssuedToken(_lastTakeToken);
    return _lastTakeToken;
  }

  /// Negative token for a device-key or background session.
  ///
  /// A separate namespace keeps `null` reserved for "legacy/unknown" and makes
  /// `containsKey`/equality meaningful. Background and device tokens share the
  /// namespace; [_sessionTokenOwners] remembers which one minted it.
  ///
  /// A device token is a hard take boundary (a device-key/foreign take, or a
  /// new file for an existing App take): it advances the transport generation,
  /// ends the previous cold-start arm and records this take's pre-start ids in
  /// the per-token ledger. [preStartIds] must be snapshotted by the caller
  /// before it drops the identity this take replaces; when omitted, the
  /// current state is snapshotted here. A background token is not a new take —
  /// it only opens the old file locally while the App take is still waiting
  /// for its own file — so it must not invalidate an in-flight list or touch
  /// the cold ledger.
  int _mintDeviceToken({required TakeOwner owner, Set<int>? preStartIds}) {
    // Every new device/background token supersedes the previous attempt's
    // remembered background sink; [_mintBackgroundTokenForAttempt] records the
    // token it mints *after* this clear.
    _clearAttemptBackgroundSink();
    Set<int>? coldPreStartIds;
    if (owner == TakeOwner.device) {
      coldPreStartIds = preStartIds ?? _coldPreStartSnapshot();
      _clearTransportObservation(advanceEpoch: true);
      _disarmColdKick();
    }
    final next = _takeIdentity.lastDeviceToken - 1;
    final token = next < 0 ? next : -1;
    _takeIdentity.noteDeviceToken(token);
    _sessionTokenOwners[token] = owner;
    while (_sessionTokenOwners.length > 16) {
      _sessionTokenOwners.remove(_sessionTokenOwners.keys.first);
    }
    if (coldPreStartIds != null) {
      _setColdTakePreStartIds(token, coldPreStartIds);
    }
    return token;
  }

  /// Mints the background token for [fileId] and, while no take token owns the
  /// stream, remembers it as this attempt's own sink together with the
  /// pre-start carry ([_lastStoppedPreStartIds]).
  ///
  /// The record is set after the mint because [_mintDeviceToken] clears it on
  /// entry. Every background mint during the same retired-take window inherits
  /// the carry (the unproven `1A06` sink and any later fresh open), so a
  /// carried id cannot be kicked by any of this window's sinks; a non-carried
  /// id — the attempt's next real file — still can. A later take token makes
  /// the record inert (the getter requires `_takeToken == null`), and every
  /// mint/clear boundary retires it.
  int _mintBackgroundTokenForAttempt(int fileId) {
    final token = _mintDeviceToken(owner: TakeOwner.background);
    if (_takeToken == null) {
      _attemptBackgroundSink = (
        token: token,
        fileId: fileId,
        preStartIds: <int>{..._lastStoppedPreStartIds},
      );
    }
    return token;
  }

  TakeOwner _ownerForToken(int token) {
    if (token > 0) return TakeOwner.app;
    return _sessionTokenOwners[token] ??
        _takeIdentity.identityForToken(token)?.owner ??
        TakeOwner.device;
  }

  static const Duration _takeIdentityWriteBudget = Duration(milliseconds: 150);

  TakeIdentity _takeIdentityFor({
    required int token,
    required TakeOwner owner,
    required TakePhase phase,
    int? fileId,
    DateTime? startedAt,
    Set<int> preStartIds = const <int>{},
    String? exactPath,
    bool fileIdWasPreExisting = false,
    bool identityUnproven = false,
    int? transportDurationMs,
  }) {
    // `currentTransportDuration` is advisory and a missing list field parses
    // as 0; only a positive value is a real observation. `0` and `null` both
    // mean "unknown" and are persisted as `null` (never as a zero duration).
    //
    // Boundary writes (`preparing`/`starting`) never inherit the cache: it can
    // still name the previous take's file after a late list page, and a take
    // that has only just begun has no current transport yet. Other phases may
    // use it only when it was observed for the file being journaled in the
    // current transport generation; a value from another file id, another
    // take epoch, or before the take was bound is not this identity's own
    // observation. An identity without a file id (a pause that arrived before
    // any binding) has no proof either. All of them stay unknown.
    final boundaryWrite =
        phase == TakePhase.preparing || phase == TakePhase.starting;
    final inheritedDuration = boundaryWrite
        ? null
        : _advisoryDurationFor(fileId);
    final rawDuration = transportDurationMs ?? inheritedDuration;
    final duration = rawDuration == null || rawDuration <= 0
        ? null
        : rawDuration;
    // A non-App identity is never proof of App ownership. A device take may
    // keep its own `paused` row proven only when the journal for this token
    // already recorded that the take reached a live edge; a pause before the
    // first live edge, a missing/damaged row or an owner mismatch stays
    // fail-closed. Background takes never become resumable, and App writes are
    // unchanged.
    var unproven = identityUnproven;
    if (owner == TakeOwner.background &&
        (phase == TakePhase.starting || phase == TakePhase.paused)) {
      unproven = true;
    } else if (owner == TakeOwner.device && phase == TakePhase.paused) {
      // Only read the journal on this rare phase; the 50 Hz live write must
      // not pay for an extra scan.
      final stored = _takeIdentity.identityForToken(token);
      unproven =
          unproven ||
          _takeIdentity.loadFailed ||
          stored?.owner != TakeOwner.device ||
          stored?.liveObserved != true;
    }
    return TakeIdentity(
      token: token,
      fileId: fileId,
      owner: owner,
      phase: phase,
      startedAt: startedAt ?? _now(),
      updatedAt: _now(),
      deviceSerial: _currentDeviceId,
      transportDurationMs: duration,
      preStartIds: preStartIds,
      exactPath: exactPath,
      fileIdWasPreExisting: fileIdWasPreExisting,
      liveObserved: phase == TakePhase.live,
      identityUnproven: unproven,
    );
  }

  void _journalTake({
    required int token,
    required TakeOwner owner,
    required TakePhase phase,
    int? fileId,
    DateTime? startedAt,
    Set<int> preStartIds = const <int>{},
    String? exactPath,
    bool fileIdWasPreExisting = false,
    bool identityUnproven = false,
    int? transportDurationMs,
    bool rollbackFailedStop = false,
  }) {
    if (!_takeIdentity.enabled) return;
    final identity = _takeIdentityFor(
      token: token,
      owner: owner,
      phase: phase,
      fileId: fileId,
      startedAt: startedAt,
      preStartIds: preStartIds,
      exactPath: exactPath,
      fileIdWasPreExisting: fileIdWasPreExisting,
      identityUnproven: identityUnproven,
      transportDurationMs: transportDurationMs,
    );
    final changed = rollbackFailedStop
        ? _takeIdentity.rollbackFailedStop(identity)
        : _takeIdentity.record(identity);
    // Edge-only: the store drops repeated facts, so a 50 Hz live write does
    // not schedule a disk write/flush per slice.
    if (changed) unawaited(_drainTakeIdentity());
  }

  Future<void> _journalTakeNow({
    required int token,
    required TakeOwner owner,
    required TakePhase phase,
    int? fileId,
    DateTime? startedAt,
    Set<int> preStartIds = const <int>{},
    String? exactPath,
    bool fileIdWasPreExisting = false,
    bool identityUnproven = false,
    int? transportDurationMs,
  }) async {
    if (!_takeIdentity.enabled) return;
    _takeIdentity.record(
      _takeIdentityFor(
        token: token,
        owner: owner,
        phase: phase,
        fileId: fileId,
        startedAt: startedAt,
        preStartIds: preStartIds,
        exactPath: exactPath,
        fileIdWasPreExisting: fileIdWasPreExisting,
        identityUnproven: identityUnproven,
        transportDurationMs: transportDurationMs,
      ),
    );
    await _drainTakeIdentity();
  }

  Future<void> _drainTakeIdentity() async {
    if (!_takeIdentity.enabled) return;
    try {
      await _takeIdentity.flush().timeout(_takeIdentityWriteBudget);
      _identityWriteFailures = 0;
    } catch (error) {
      _identityWriteFailures++;
      logAppError('take identity journal flush failed', error);
    }
  }

  /// Ask the device whether it is already recording.
  ///
  /// Returns `true`/`false` when a `device_info` that arrived after the request
  /// answered, and `null` when the write failed, the packet never came or the
  /// answer was unusable. Only `false` creates an `_AppTake`.
  Future<bool?> _probeDeviceRecording() async {
    if (!_ble.isConnected) return null;
    final probe = Completer<bool?>();
    try {
      // Capture the BLE receive order *before* the request goes out. A
      // `device_info` that was already received (even if its stream event is
      // processed later) has `rxSeq <= baseline` and can never answer this
      // probe. A response received after the request has a larger sequence.
      _startProbeRxBaseline = _ble.rxSeq;
      // The counter fallback only serves BLE implementations/fakes that do not
      // stamp `rxSeq` (production `BleService` always does). It must be armed
      // *before* the write: the shared wire arbiter completes the write future
      // a microtask later than the old future chain did, so a packet delivered
      // while that future is completing would otherwise be processed before
      // this method could arm the fallback. The rxSeq check above remains the
      // real freshness guard.
      _startProbeFallbackBaseline = _deviceInfoPackets;
      _startProbeFallbackArmed = true;
      _startProbe = probe;
      final sent = await _sendChecked(DeviceCommands.getDeviceInfo());
      if (!sent) return null;
      // From here on, only a newly processed no-rxSeq packet may answer it. A
      // packet that already answered during the write completed the probe.
      _startProbeFallbackBaseline = _deviceInfoPackets;
      final result = await probe.future.timeout(
        deviceStartProbeTimeout,
        onTimeout: () => null,
      );
      // A fresh "not recording" answer is proof the device is idle again.
      if (result == false) _clearDeviceTakeMayBeOpenForCurrentDevice();
      return result;
    } catch (_) {
      return null;
    } finally {
      _startProbeFallbackArmed = false;
      if (identical(_startProbe, probe)) _startProbe = null;
    }
  }

  /// Bounded, fail-closed drain of pending auto-delete candidates before a new
  /// take. Only called after `_probeDeviceRecording()` returned `false`.
  ///
  /// A5: a manual start used to clear every candidate, so a deletion the
  /// finished take had already scheduled was silently skipped. The drain gives
  /// those candidates one bounded chance on a device that was just proven
  /// idle, then stops. It never relaxes a delete guard: the normal policy,
  /// complete-local-copy and exact `payloadBytes` checks are still the only
  /// way to reach a `1A/10`, and nothing is deleted without the Mac-local copy.
  ///
  /// Freshness is strict: a manifest byte count is used only when a complete
  /// inventory generation *started after* the candidate's `done`, on the same
  /// recorder and link. The `1A/0E` single-page path carries no request time,
  /// so it can never prove that and only holds here.
  Future<void> _drainPendingDeviceDeletesBeforeStart(Duration budget) async {
    if (!autoDeleteDeviceRecordings || _pendingDeviceDeletes.isEmpty) return;
    // Another delete pass already owns the serial lane. Waiting for it would
    // make the start unbounded; its own guards see `_takeStartInProgress`
    // (facts hold, `1A/10` tombstone), and whatever it leaves behind is either
    // retired after `01` or finished by the post-take flush.
    if (_deviceDeleteFlushRunning || _deviceDeleteConfirmationActive) {
      stderr.writeln(
        '[MicMode] pre-start delete drain skipped: another delete pass is '
        'running',
      );
      return;
    }
    // This pass owns the candidates until `01`: no settle/retry timer may race
    // it. Only a failed start re-arms the ladder.
    _deviceDeleteFlushTimer?.cancel();
    _deviceDeleteFlushTimer = null;
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteRetryAttempts = 0;

    final startedAt = _deleteClock.elapsed;
    final takeEpoch = _takeEpoch;
    bool timedOut() => _deleteClock.elapsed - startedAt >= budget;
    bool aborted() =>
        _disposed ||
        !connected ||
        !_ble.isConnected ||
        _explicitDisconnect ||
        recording ||
        recordingPaused ||
        realtimeState.active ||
        deviceTakeMayBeOpen ||
        _takeEpoch != takeEpoch;

    var candidates = _drainableDeleteCandidates();
    if (candidates.isEmpty) return;

    if (candidates.any((c) => _freshDevicePayloadBytesFor(c) == null)) {
      await _requestPreStartInventory(
        startedAt: startedAt,
        budget: budget,
        aborted: aborted,
      );
      if (aborted()) return;
      candidates = _drainableDeleteCandidates();
      if (candidates.isEmpty) return;
    }
    // A manual delete may have started while the inventory was in flight. Its
    // flow is user-initiated and owns the ACK window; waiting behind it would
    // make this start unbounded, so the drain gives up (fail closed) and the
    // candidate is retired or resolved after the take.
    if (_deviceDeleteFlushRunning || _deviceDeleteConfirmationActive) return;

    var changed = false;
    await _withDeviceDeleteLock(() async {
      try {
        for (final candidate in candidates) {
          if (aborted() || timedOut()) break;
          final id = candidate.fileId;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          if (candidate.deleteWritten) continue;
          if (candidate.deviceId != _currentDeviceId) continue;
          if (!_candidateIdentityStillValid(candidate)) {
            // The journal no longer proves this is the same finalized take at
            // the same exact path (or its write was never persisted).
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.fileIdReused,
              localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
              deviceId: candidate.deviceId,
            );
            continue;
          }
          final manifestBytes = _freshDevicePayloadBytesFor(candidate);
          // No inventory started after this candidate's `done`: hold. The
          // candidate is retired once `01` succeeds (fail closed: the device
          // file stays and no delete is written).
          if (manifestBytes == null) break;

          var opusExists = false;
          var opusLength = -1;
          try {
            final file = File(candidate.opusPath);
            opusExists = file.existsSync();
            if (opusExists) opusLength = file.lengthSync();
          } catch (_) {}
          final facts = DeviceDeleteFacts(
            autoDeleteEnabled: autoDeleteDeviceRecordings,
            hasAppTake: true,
            appStopRequested: true,
            takePaused: false,
            takeInterrupted: false,
            takeFileId: id,
            finalFileId: id,
            bytesReceived: candidate.bytesReceived,
            sequenceGaps: candidate.sequenceGaps,
            resumedSession: candidate.resumedSession,
            integritySuspect: candidate.integritySuspect,
            opusExists: opusExists,
            opusLength: opusLength,
            devicePayloadBytes: manifestBytes,
            // This drain is the `_takeStartInProgress` holder itself; only a
            // real take can block it here.
            currentlyRecording: recording || recordingPaused,
            realtimeActive: realtimeState.active,
            fileIdWasPreExisting: candidate.fileIdWasPreExisting,
            identityUnproven: candidate.identityUnproven,
          );
          // hold/drop: leave the candidate untouched. A successful `01`
          // retires it; a failed `01` lets the normal flush re-decide.
          if (_deletePolicy.decide(facts) != DeleteDecision.delete) break;
          final probeVerdict = await _probeOpusSamples(
            candidate.exactPath,
            fileId: id,
            force: candidate.forceProbe,
          );
          if (aborted() || timedOut()) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          if (probeVerdict != OpusSampleVerdict.ok) {
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.localIncomplete,
              localCopyConfirmed: false,
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln(
              '[MicMode] keep device file $id: opus sample probe '
              '${probeVerdict.name}',
            );
            continue;
          }

          _deviceDeleteConfirmationDepth++;
          try {
            await _waitDeleteAckQuietWindow();
            if (aborted() || timedOut()) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            final write = await _deleteDeviceFileLocked(
              id,
              allowDuringTakeStart: true,
              stillValid: () => identical(_pendingDeviceDeletes[id], candidate),
            );
            if (write == null) {
              // A replaced candidate (discarded/reused while queued) must not
              // inherit this write's pending status: keep draining the rest.
              if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.pending,
                reason: DeviceDeleteReason.disconnected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            final ack = await write.ack;
            if (aborted()) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            // Refused/aborted: no delete was applied; keep the intent.
            if (ack.status == _DeleteAckStatus.rejected) {
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.kept,
                reason: DeviceDeleteReason.ackRejected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            if (ack.status == _DeleteAckStatus.aborted) {
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.disconnected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            // A completed write (even with a lost ACK) is not a deletion. It
            // survives this take and is confirmed by a later pass.
            candidate.deleteWritten = true;
            candidate.writeCompletedElapsed = write.writeCompletedElapsed;
            candidate.emptyListConfirmations = 0;
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.unknown,
              reason: DeviceDeleteReason.awaitingConfirmation,
              localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            if (timedOut()) break;
            final evidence = await _boundedPreStartConfirmation(
              candidate,
              timedOut: timedOut,
              aborted: aborted,
            );
            if (_disposed) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            if (evidence == _AutoDeleteEvidence.confirmed) {
              _pendingDeviceDeletes.remove(id);
              files.removeWhere((f) => f.fileId == id);
              selectedFileIds.remove(id);
              changed = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.deleted,
                reason: DeviceDeleteReason.confirmed,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln('[MicMode] deleted device file $id before start');
            } else {
              // Anything else: `deleteWritten` stays set, so the candidate
              // crosses the new take and a later pass re-confirms or re-writes.
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: evidence == _AutoDeleteEvidence.present
                    ? DeviceDeleteStage.kept
                    : DeviceDeleteStage.unknown,
                reason: switch (evidence) {
                  _AutoDeleteEvidence.present =>
                    DeviceDeleteReason.stillPresent,
                  _AutoDeleteEvidence.retryList =>
                    DeviceDeleteReason.awaitingConfirmation,
                  _AutoDeleteEvidence.unusable =>
                    DeviceDeleteReason.listTimeout,
                  _AutoDeleteEvidence.confirmed => DeviceDeleteReason.confirmed,
                },
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
            }
          } finally {
            if (_deviceDeleteConfirmationDepth > 0) {
              _deviceDeleteConfirmationDepth--;
            }
            if (_deviceDeleteConfirmationDepth == 0) {
              _deviceDeleteAckWaiter = null;
              _deviceDeleteAckArmedElapsed = null;
            }
          }
        }
      } finally {
        if (changed) await _persistSettings();
      }
    });
    if (aborted()) return;
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
  }

  /// Candidates this drain may write: unwritten, current recorder, still
  /// pending. A candidate whose `1A/10` already went out needs confirmation,
  /// not a second write, and is left to the normal flush.
  List<_DeleteCandidate> _drainableDeleteCandidates() => _pendingDeviceDeletes
      .values
      .where(
        (c) =>
            c.deviceId == _currentDeviceId &&
            !c.deleteWritten &&
            _candidateIdentityStillValid(c),
      )
      .toList(growable: false);

  /// Manifest bytes from the most recent complete inventory generation, or
  /// null when that generation cannot prove this candidate's file size.
  int? _freshDevicePayloadBytesFor(_DeleteCandidate candidate) {
    final evidence = _lastFreshInventory;
    if (evidence == null) return null;
    if (evidence.deviceId != _currentDeviceId) return null;
    if (evidence.connectionEpoch != _connectionEpoch) return null;
    if (evidence.snapshot.suspect) return null;
    if (evidence.snapshot.startedAtElapsed <= candidate.finalizedAtElapsed) {
      return null;
    }
    for (final entry in evidence.snapshot.files) {
      if (entry.fileId == candidate.fileId) return entry.payloadBytes;
    }
    return null;
  }

  /// One non-publishing inventory generation for the pre-start drain, bounded
  /// by the caller's remaining budget.
  Future<void> _requestPreStartInventory({
    required Duration startedAt,
    required Duration budget,
    required bool Function() aborted,
  }) async {
    bool timedOut() => _deleteClock.elapsed - startedAt >= budget;
    // An in-flight generation might already be the fresh one; wait for it
    // within the budget instead of starting behind it (a non-coalescing start
    // would otherwise wait for that run's full timeout).
    final active = _activeFileListRun;
    if (active != null && !active.done) {
      while (!active.done && !timedOut() && !aborted()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (!active.done || aborted() || timedOut()) return;
      // That generation may already be the fresh manifest we needed.
      if (_drainableDeleteCandidates().every(
        (c) => _freshDevicePayloadBytesFor(c) != null,
      )) {
        return;
      }
    }
    final run = await _beginFileListRun(
      // The `deleteConfirm` prefix keeps this generation non-publishing: it
      // must never rewrite `files` or re-arm the delete ladder by itself.
      'deleteConfirmPreStart',
      coalesce: false,
      bypassBusyGuard: true,
    );
    if (run == null) return;
    while (!run.done && !timedOut() && !aborted()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (!run.done) {
      // Abort our own generation so a later non-coalescing list does not wait
      // for its full page/run timeout. It never publishes, so `files` is safe.
      _finishFileListRun(run, _FileListResult.timeout, suspect: true);
    }
  }

  /// [_confirmAutoDeleteWithList] bounded by the pre-start drain budget.
  ///
  /// Abandoning the wait never discards the write: the caller keeps
  /// `deleteWritten` and the post-take flush confirms or rewrites it.
  Future<_AutoDeleteEvidence> _boundedPreStartConfirmation(
    _DeleteCandidate candidate, {
    required bool Function() timedOut,
    required bool Function() aborted,
  }) async {
    _AutoDeleteEvidence? evidence;
    var done = false;
    var failed = false;
    unawaited(
      _confirmAutoDeleteWithList(candidate).then(
        (value) {
          evidence = value;
          done = true;
        },
        onError: (Object _) {
          failed = true;
          done = true;
        },
      ),
    );
    while (!done && !timedOut() && !aborted()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (!done) {
      // Abort our own confirmation generation so it does not delay the next
      // list request; the candidate keeps `deleteWritten`.
      final run = _activeFileListRun;
      if (run != null && run.origin == 'deleteConfirmAuto' && !run.done) {
        _finishFileListRun(run, _FileListResult.timeout, suspect: true);
      }
      return _AutoDeleteEvidence.unusable;
    }
    if (failed || evidence == null) return _AutoDeleteEvidence.unusable;
    return evidence!;
  }

  /// Retires delete intents whose `1A/10` never went out, after `01` succeeded.
  ///
  /// The device may reuse a file id for the new take; an unwritten candidate
  /// carries no proof that the id still names the previous (finished) file, so
  /// replaying it later could delete audio the App did not record. The device
  /// file is kept and no local copy is touched (fail closed).
  void _retireUnwrittenDeleteCandidatesForNewTake() {
    final retired = <_DeleteCandidate>[];
    _pendingDeviceDeletes.removeWhere((id, candidate) {
      if (candidate.deleteWritten) return false;
      retired.add(candidate);
      return true;
    });
    if (retired.isEmpty) return;
    for (final candidate in retired) {
      _recordDeviceDeleteStatus(
        fileId: candidate.fileId,
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.supersededByNewTake,
        localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
        deviceId: candidate.deviceId,
      );
    }
    stderr.writeln(
      '[MicMode] retire ${retired.length} unwritten delete candidate(s) after '
      'start: ${retired.map((candidate) => candidate.fileId).join(",")}',
    );
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
    unawaited(_persistSettings());
  }

  /// Drops a candidate whose file id a take reported while a start owns the
  /// drain window.
  ///
  /// The device reopening/reporting the same id means the file is live (or the
  /// id was reused). A pending delete for it — written or not — would target
  /// audio this App did not finish, so the intent is dropped fail closed.
  void _discardDeleteCandidateReusedByTake(int? fileId) {
    if (!_takeStartInProgress || fileId == null || fileId <= 0) return;
    final candidate = _pendingDeviceDeletes.remove(fileId);
    if (candidate == null) return;
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.fileIdReused,
      localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
      deviceId: candidate.deviceId,
    );
    stderr.writeln(
      '[MicMode] keep device file $fileId: a take reported it during the '
      'pre-start drain',
    );
    unawaited(_persistSettings());
  }

  /// Drops every device-delete intent for [fileId] after its id was reused.
  ///
  /// Both structures are fail-closed inputs: a candidate may already carry a
  /// written `1A/10` intent, and a claim may be waiting for a background pull.
  /// Neither can prove it still names the bytes the App recorded once the
  /// stream reports the id for a new take, so both are retired and the device
  /// file is kept.
  void _retireDeleteStateForReusedFile(int fileId) {
    final candidate = _pendingDeviceDeletes.remove(fileId);
    final claim = _offlineDeleteClaims.remove(fileId);
    final existing = _deviceDeleteStatuses[fileId];
    if (candidate == null && claim == null && existing == null) return;
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.fileIdReused,
      localCopyConfirmed: candidate == null
          ? false
          : _candidateLocalCopyConfirmed(candidate),
      deviceId: candidate?.deviceId ?? claim?.deviceId ?? existing?.deviceId,
    );
    if (candidate != null || claim != null) {
      stderr.writeln(
        '[MicMode] keep device file $fileId: the stream reported the id for a '
        'new take',
      );
      if (_pendingDeviceDeletes.isEmpty) {
        _deviceDeleteRetryAttempts = 0;
        _deviceDeleteRetryTimer?.cancel();
        _deviceDeleteRetryTimer = null;
      }
      unawaited(_persistSettings());
    }
  }

  /// Drops catalogue rows that still present a reused id's old derived bytes.
  ///
  /// The stream has just moved (or is about to move) every same-id export of
  /// the previous take into `exports/.quarantine`, but a `.wav` row that won
  /// the old catalogue order would still name a file the new take does not own
  /// and could point playback at it. This is pure catalogue bookkeeping, so it
  /// runs on both fresh-open edges regardless of whether the reuse was proven:
  /// losing a row never loses audio. The canonical `<id>.opus` row is the new
  /// take's own file and is always kept. Delete state, transcripts, aliases and
  /// playback are deliberately untouched here (they stay on the proven path).
  void _invalidateReusedFilePresentation(int fileId) {
    final canonical = '$fileId.opus';
    final remaining = <String>[
      for (final path in exportedPaths)
        if (!(ExportCatalog.fileIdFromPath(path) == fileId &&
            p.basename(path) != canonical))
          path,
    ];
    if (remaining.length == exportedPaths.length) return;
    _replaceExportedPaths(remaining);
  }

  /// Removes the previous take's local catalogue row and sidecars for [fileId].
  ///
  /// The stream has already quarantined the old audio (or is about to, for a
  /// supersede finalize). The canonical `<id>.wav`/`<id>.opus` must stop being
  /// presented as the new take's local copy: keeping a stale row would also
  /// win [ExportCatalog.newestPathsFirst] over the new `.opus` and make the
  /// session point at a file that no longer exists. Transcripts, speaker
  /// aliases, durations and translations for that id belong to the old bytes
  /// and are dropped with it; the audio itself stays in `exports/.quarantine`.
  ///
  /// Only called on a *proven* reuse (see [_streamFreshReuseIsProven]). The
  /// catalogue-row projection cleanup that must run unconditionally lives in
  /// [_invalidateReusedFilePresentation].
  Future<void> _retireLocalSidecarsForReusedFile(
    int fileId, {
    TakeIdentity? oldTake,
  }) async {
    // The id now names new bytes: a cleanup marker for the old Opus must never
    // suppress the new take's WAV conversion.
    await (await _wavMarkerStore()).remove(fileId);
    _wavCleanupLabels.remove(fileId);
    // The transcript token describes the old take's bytes. It must be retired
    // with the id even when the strict path check below fails closed: keeping
    // it could let an old final's token masquerade as the new take's text in
    // [recordingView].
    _asrFinalTokenByFileId.remove(fileId);
    final exactPath = oldTake?.exactPath;
    if (exactPath == null) {
      // Without the old take's exact path there is no proof which bytes a
      // transcript/alias/duration belongs to. Fail closed: keep every sidecar
      // (the old audio itself is already preserved in quarantine).
      stderr.writeln(
        '[MicMode] keep sidecars for reused $fileId: no exact old path',
      );
      return;
    }
    final oldPaths = <String>{
      exactPath,
      p.join(p.dirname(exactPath), '$fileId.opus'),
      p.join(p.dirname(exactPath), '$fileId.wav'),
      p.join(p.dirname(exactPath), '$fileId.ogg'),
      p.join(p.dirname(exactPath), '$fileId.opus.bin'),
    };
    bool isOldSidecar(String path) =>
        oldPaths.contains(path) && p.basename(path) != '$fileId.opus';
    if (_transcriptsLoadPending) {
      _tombstoneTranscriptFileId(fileId);
      for (final path in oldPaths) {
        _tombstoneTranscriptPath(path);
      }
      _transcriptDeletedMetadataKeys.add('file:$fileId');
      _transcriptDeletedTranslationKeys.add('file:$fileId');
    }
    final removedPaths = <String>[
      for (final path in exportedPaths.toList())
        if (ExportCatalog.fileIdFromPath(path) == fileId && isOldSidecar(path))
          path,
    ];
    transcriptsByPath.removeWhere((path, _) => isOldSidecar(path));
    // The canonical `<id>.opus` row is the new take's own audio path, but a
    // transcript already stored under it was written for the old bytes (finals
    // are dual-keyed by path + fileId). Drop it with the id; otherwise
    // [recordingView] would show the old take's text for the new take whenever
    // the fileId is reused.
    transcriptsByPath.remove(p.join(p.dirname(exactPath), '$fileId.opus'));
    speakerAliasesByPath.removeWhere((path, _) => isOldSidecar(path));
    _localDurations.removeWhere((path, _) => isOldSidecar(path));
    transcriptsByFileId.remove(fileId);
    speakerAliasesByFileId.remove(fileId);
    final key = 'file:$fileId';
    _transcriptMetadata.remove(key);
    _recordingTranslations.remove(key);
    if (removedPaths.isNotEmpty) {
      final drop = removedPaths.toSet();
      _replaceExportedPaths(
        exportedPaths.where((path) => !drop.contains(path)),
      );
    }
    // A WAV conversion still running for the old bytes no longer needs a book
    // entry here: it captured the file id's fresh-open epoch and quarantines
    // its own output when that epoch changed. A stale `<id>.wav` that already
    // landed is handled by the stream's fresh scan and by
    // [_invalidateReusedFilePresentation] (row) / the next conversion
    // (artifact).
    await _persistTranscripts();
  }

  /// Moves a superseded derived file out of the export directory.
  ///
  /// Quarantine (never delete) keeps the old bytes recoverable; the catalogue
  /// row is dropped either way so the reused id can point at the new take. The
  /// row is dropped *before* the existence check: a file that already vanished
  /// must not keep a phantom row that claims the new take has a local copy.
  Future<void> _quarantineStaleExport(String path) async {
    _wavArtifactEpochs.remove(path);
    _replaceExportedPaths(exportedPaths.where((listed) => listed != path));
    try {
      final file = File(path);
      if (!await file.exists()) return;
      final dir = await _localExportDirectory();
      final quarantine = Directory(p.join(dir.path, '.quarantine'));
      await quarantine.create(recursive: true);
      final target = p.join(
        quarantine.path,
        quarantinedExportFileName(
          p.basename(path),
          null,
          DateTime.now().microsecondsSinceEpoch,
        ),
      );
      await file.rename(target);
    } catch (error) {
      debugPrint('[Exports] stale export quarantine failed: $error');
    }
  }

  /// Lets the auto-delete pass that the previous take's final already
  /// scheduled decide before a queued start resets the previous take token.
  ///
  /// The queue waits for that already-armed pass so a deletion the finished
  /// take scheduled is not cancelled by a start. Candidates that pass could
  /// not finish are then handled by the pre-start drain (bounded) and, only
  /// after `0x18/82 01`, retired or kept by
  /// [_retireUnwrittenDeleteCandidatesForNewTake].
  Future<void> _awaitDueDeviceDeleteFlush() async {
    if (!autoDeleteDeviceRecordings || _pendingDeviceDeletes.isEmpty) return;
    final deadline = DateTime.now().add(
      deviceDeleteFlushDelay + const Duration(seconds: 2),
    );
    while (!_disposed &&
        DateTime.now().isBefore(deadline) &&
        (_deviceDeleteFlushTimer != null || _deviceDeleteFlushRunning)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Drops the previous take token but keeps its finalize-tail claims.
  ///
  /// Pending delete candidates are deliberately **not** dropped here. The
  /// pre-start drain may already have sent `1A/10` for one of them, and that
  /// deletion still has to be confirmed. Unwritten candidates are retired only
  /// once `0x18/82 01` actually succeeded
  /// ([_retireUnwrittenDeleteCandidatesForNewTake]); a failed start keeps them
  /// so the normal flush can still finish the previous take's delete.
  ///
  /// Finalize-tail claims are kept as well (A5): a quick stop→start used to
  /// retire every claim here while its `1A0A done` confirmation was still in
  /// flight, so "delete when done" silently skipped the file. A claim is not
  /// inherited take state — it pins the recorder id, take token, exact path
  /// and manifest bytes, and the completion path re-verifies each of them.
  /// The fail-closed exits are unchanged: a new take reusing the file id
  /// retires the claim ([_retireDeleteStateForReusedFile]), another recorder
  /// drops it ([_beginDeviceActionScope]), and a manifest that changed after
  /// final can never satisfy it.
  Future<void> _resetDeviceDeleteSession() async {
    // The previous take retires here (including a failed/cancelled `01`); its
    // pre-start ids must survive into the next arm/ledger.
    _rememberRetiredPreStartIds(_takeToken, take: _appTake);
    _appTake = null;
    // `currentTransportDuration` belongs to the file the *previous* take was
    // streaming. A stale list page can write it again after that take's
    // status 0 (the `status0` inventory may still name the old current
    // transport), so clearing the file id alone is not enough. The store
    // merges durations by max, so one inherited value would otherwise shadow
    // the new take's real duration and veto its explicit resume. The identity
    // file id and binding time are part of the same observation and go with
    // it; the epoch advances only once `01` actually succeeded.
    _clearTransportObservation();
    // An App start is an explicit take boundary: no previous cold arm may
    // survive it.
    _disarmColdKick();
    // A new take neither inherits the previous take's stream identity nor a
    // pending resume hint. The new token is minted once `01` succeeded.
    _takeToken = null;
    _clearAttemptBackgroundSink();
    _resumeHint = null;
    // Finalize-tail claims survive the token reset: they still name the
    // previous take's file through their own pinned identity (device, token,
    // exact path, manifest bytes), and only the completion path — never a new
    // take — may turn one into a delete candidate. See the method docs.
  }

  Future<void> pauseRecord() async {
    if (!recording) {
      statusMessage = '当前没有录音';
      notifyListeners();
      return;
    }
    final sent = await _sendChecked(
      DeviceCommands.pauseRecord(),
      label: '正在暂停录音…',
    );
    if (!sent) return;
    // Remember which take this pause belongs to: its later device echo is not
    // a claim to be verified (see `_armPauseClaim`).
    _appPauseEpoch = _takeEpoch;
    // Optimistic; device will confirm via 0x18/0x82 status 0/2.
    _applyRecordStatus(2, source: 'app_pause');
  }

  /// Resumes the take that is still open on the device.
  ///
  /// This is *not* a new take: `0x18/0x82 01` continues the same file, the
  /// App's take token stays paused (so auto-delete still refuses the file),
  /// and `isResume` keeps `_applyRecordStatus` from starting a new live
  /// session even when the wire status was reset by a reconnect.
  Future<void> resumeRecord() async {
    if (!recordingPaused) {
      statusMessage = '当前没有暂停的录音';
      notifyListeners();
      return;
    }
    if (blocksRecordingControl) {
      errorMessage = '设备正忙，请稍后再试';
      notifyListeners();
      return;
    }
    if (_resumeInFlight) return;
    _resumeInFlight = true;
    final fileIdHint =
        _currentRecording?.fileId ??
        realtimeState.fileId ??
        _deviceReportedFileId;
    final hadAppTake = _appTake != null;
    final wasAppTakeStarted = _appTakeStarted;
    // A long pause final drops the in-memory take (the token stays paused in
    // the journal); rebuild it before `01` so any 1A06/status-1 ACK arriving
    // while the write is in flight recognizes this resume instead of minting a
    // device take.
    final pinned = _pinPausedAppTake(fileIdHint);
    final createdPinned = !hadAppTake && pinned != null;
    if (pinned != null) {
      pinned.appStopRequested = false;
      _appTake = pinned;
    }
    _resumePendingTake = pinned;
    // A long pause finalizes the live session; the following listFiles-driven
    // start must reopen the same export instead of quarantining it as a new
    // take. The hint is one-shot and only matches this take/file.
    final hint = _ResumeHint(
      takeToken: pinned?.token ?? _takeToken,
      fileId: pinned?.fileId ?? fileIdHint,
    );
    _resumeHint = hint;
    final gate = _openStartAckGate(isResume: true);
    _takeStartInProgress = true;
    var committed = false;
    try {
      final sent = await _sendChecked(
        DeviceCommands.startRecord(),
        label: '正在继续录音…',
        onWireStarted: () => gate.wireStarted = true,
      );
      if (!sent) {
        // A resume `01` that was already on the wire when a passive link drop
        // abandoned the wait may still have reopened the device take.
        _preserveUncertainAppStartOnWire(gate, sent: false);
        if (identical(_resumeHint, hint)) _resumeHint = null;
        if (createdPinned &&
            identical(_appTake, pinned) &&
            !pinned.appStopRequested) {
          _appTake = null;
          _appTakeStarted = wasAppTakeStarted;
        }
        // A failed resume write must not revive the paused take. Deferred
        // status-1/1A06 frames are dropped like a short pause: replaying them
        // with no `_appTake` would keep the old paused token and wire status 2
        // and turn the paused take back into a recording on the old identity.
        if (identical(_resumePendingTake, pinned)) _resumePendingTake = null;
        _discardStartAckGate();
        return;
      }
      if (!_startAckGateLive(gate)) {
        // A stop proof or teardown superseded this resume while `01` was on
        // the wire: do not let the late ACK revive recording. A stop proof is
        // not proof that the later `01` did not restart the device, so keep
        // the fail-closed stop latch unless this was an explicit teardown.
        _preserveUncertainAppStartOnWire(gate, sent: true);
        if (identical(_resumeHint, hint)) _resumeHint = null;
        if (createdPinned &&
            identical(_appTake, pinned) &&
            !pinned.appStopRequested) {
          _appTake = null;
          _appTakeStarted = wasAppTakeStarted;
        }
        return;
      }
      _markAppDeviceTakeOpen(deviceId: gate.deviceId);
      _appTakeStarted = true;
      // `_appTake.paused` is monotonic: a take that was ever paused must stay
      // vetoed from auto-delete even after resume reports "recording".
      // Short pause: re-arm the same live file. A false result means the stream
      // already finalized (long pause), had no key, or the write failed; either
      // way 0x18 01 succeeded, so the App must follow the device. Resolving the
      // current file is left to `_maybeStartAutoRealtime`/`listFiles` below — a
      // fallback `_startCurrentRecordingTransfer(oldId)` here would race it and
      // re-append an already finalized file.
      final rearmed = await _realtime.resumeCurrentFile();
      if (!_startAckGateLive(gate)) {
        _preserveUncertainAppStartOnWire(gate, sent: true);
        if (identical(_resumeHint, hint)) _resumeHint = null;
        // A stop proof that landed while the realtime re-arm write was in
        // flight can let that write complete after the controller already
        // abandoned the resume. Tear down the newly-published live state so a
        // stopped take cannot keep `realtimeActive` blocking delete recovery.
        if (!recording && !recordingPaused && realtimeState.active) {
          await _realtime.stop();
        }
        return;
      }
      if (rearmed && identical(_resumeHint, hint)) _resumeHint = null;
      _applyRecordStatus(1, source: 'app_resume', isResume: true);
      _closeStartAckGateAndReplay(gate);
      _pausedAppTakeMemo = null;
      committed = true;
    } finally {
      if (identical(_resumePendingTake, pinned)) {
        _resumePendingTake = null;
      }
      if (identical(_startAckGate, gate)) _discardStartAckGate();
      _takeStartInProgress = false;
      _resumeInFlight = false;
      if (!committed && !_disposed) {
        _resumeAutoDeletesAfterStartAbort();
      }
    }
  }

  /// Stops the self-test's take — but only while it is still *this* take.
  ///
  /// The token guard is the ownership proof: a superseded or queued run never
  /// stops a take it does not own, and the "当前没有录音" path is never hit.
  Future<void> _stopSelfTestTake(int _, int takeToken) async {
    if (_disposed) return;
    if (_takeToken != takeToken || !(recording || recordingPaused)) return;
    await stopRecord();
  }

  /// Drops a queued self-test start that still belongs to [attempt].
  bool _cancelQueuedSelfTestStart(int attempt) {
    if (!_startQueued || _startQueuedAttemptId != attempt) return false;
    // Detach the ownership first: `_clearQueuedStart` must not report this
    // attempt as abandoned (the runner finishes it as cancelled instead).
    _startQueuedAttemptId = null;
    _clearQueuedStart();
    return true;
  }

  /// Ends the current take. Payload `00` is a real stop on D3200 firmware
  /// 04.92: the device answers with a status-0 frame (and finalizes the file).
  Future<void> stopRecord() async {
    _resumeHint = null;
    final recoveringUnknownTake = deviceTakeMayBeOpen && connected;
    final appTakeMayBeOpen = _appDeviceTakeOpenForCurrentDevice && connected;
    // A stop also cancels a start queued behind the previous take: the user
    // asked for nothing to run, so the deferred `0x18/82 01` must not fire.
    final wasQueued = _startQueued;
    _clearQueuedStart();
    _finishRecordingShortcut();
    if (!recording &&
        !recordingPaused &&
        !recoveringUnknownTake &&
        !appTakeMayBeOpen) {
      statusMessage = wasQueued ? '已取消自动开始' : '当前没有录音';
      if (wasQueued) _showStartCancelNotice();
      notifyListeners();
      return;
    }
    // A resume `01` still on the wire must not apply its late ACK after this
    // stop: tombstone the gate so the continuation abandons the resume.
    _tombstoneStartAckGate();
    // Any live-start attempt (including a queued `1A/11`) belongs to the take
    // this stop ends. Bumping the generation tombstones it so it can never
    // open a session after the user stopped, and the queued id is dropped.
    _liveStartGeneration++;
    _liveStartQueuedFileId = null;
    _liveStartQueuedToken = null;
    _liveStartInFlightFileId = null;
    _liveStartInFlightToken = null;
    // Mark the App stop *before* the write: a status-0 / 1A0A that races the
    // command must already be attributable to this App take.
    var take = _appTake;
    if (take == null && (recordingPaused || _pausedAppTakeMemo != null)) {
      take = _pinPausedAppTake(
        _deviceReportedFileId ??
            realtimeState.fileId ??
            _currentRecording?.fileId,
      );
      if (take != null) {
        take.appStopRequested = false;
        _appTake = take;
      }
    }
    if (take != null) {
      take.appStopRequested = true;
      _journalTake(
        token: take.token,
        owner: TakeOwner.app,
        phase: TakePhase.stopping,
        fileId: take.fileId ?? _deviceReportedFileId,
        startedAt: take.startedAt,
        preStartIds: take.preStartIds,
        fileIdWasPreExisting: take.fileIdWasPreExisting,
        identityUnproven: take.identityUnproven,
      );
    }
    final generation = ++_stopFallbackGeneration;
    // The stop is pending from *before* the write: a status-1 frame for the
    // take the user starts next can arrive while the write still awaits the
    // wire, and it must already be adopted. The predicate is the same
    // one the old post-write marker used, so an unknown take's stop (no live
    // take to end) still arms no adoption.
    final armStoppedTake = _takeToken;
    final stopWasLive =
        _recordWireStatus != 0 ||
        recording ||
        recordingPaused ||
        _appDeviceTakeOpenForCurrentDevice;
    final stopRequestedAt = _now();
    if (stopWasLive) _appStopRequestedAt = stopRequestedAt;
    final sent = await _sendChecked(
      DeviceCommands.stopRecord(),
      label: '正在结束录音…',
    );
    if (!sent) {
      // No stop was requested; keeping the flag would let a later device-key
      // stop look App-owned. Fail safe: this take becomes unverifiable.
      if (take != null && identical(_appTake, take)) {
        take.appStopRequested = false;
        _journalTake(
          token: take.token,
          owner: TakeOwner.app,
          phase: take.paused ? TakePhase.paused : TakePhase.live,
          fileId: take.fileId ?? _deviceReportedFileId,
          startedAt: take.startedAt,
          preStartIds: take.preStartIds,
          fileIdWasPreExisting: take.fileIdWasPreExisting,
          identityUnproven: take.identityUnproven,
          rollbackFailedStop: true,
        );
      }
      // A stop that never went out must not leave the pre-send pending marker
      // behind. If the await window already adopted a device take, the marker
      // was consumed by `_resetTakeScopedLatches` and the token changed: that
      // take keeps its own latches.
      if (stopWasLive && _takeToken == armStoppedTake) {
        _clearAppStopWait();
      }
      return;
    }
    // A successful stop write is a take boundary for the previous cold arm.
    // Record the file it ended before status 0 clears the observation: the
    // next cold/device take must treat it as pre-start even when its RTC
    // timestamp is still inside the clock-skew tolerance. Only disarm the arm
    // of the take this write ended: a device take adopted during the await
    // already armed its own inventory fallback.
    if (_takeToken == armStoppedTake) {
      _disarmColdKick();
      // The stop ended this attempt's live sink; do not let a later page use
      // its background record as proof of the next take.
      _clearAttemptBackgroundSink();
    }
    final stoppedId =
        take?.fileId ??
        _deviceReportedFileId ??
        realtimeState.fileId ??
        _currentRecording?.fileId;
    if (stoppedId != null) _lastStoppedFileId = stoppedId;
    // The device normally answers with status 0, which also carries the
    // duration. If that notification is lost, apply stop locally. A status 0
    // that raced the write (even inside the await window) already cleared the
    // pending marker and the token, so it is never re-armed here.
    unawaited(
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (_disposed || generation != _stopFallbackGeneration) return;
        if (recording ||
            recordingPaused ||
            _appDeviceTakeOpenForCurrentDevice ||
            (deviceTakeMayBeOpen && connected)) {
          _applyRecordStatus(0, source: 'app_stop_fallback');
        }
      }),
    );
  }

  /// Feishu `onAudioStatusChanged` / device-info recording bit:
  /// status `0` stop, `1` recording, `2` pause.
  /// Last wire status: 0=stop, 1=recording, 2=pause (for resume vs new take).
  int _recordWireStatus = 0;
  int _stopFallbackGeneration = 0;

  /// Set before the App stop write for a live take; cleared by its status 0,
  /// by an adopted device take, or by a failed write that changed no take.
  ///
  /// Deliberately independent of `_AppTake`: a probe-timeout App start has no
  /// `_AppTake`, but its stop still has to keep the device take the user
  /// starts next from being killed by the 2 s [stopRecord] fallback. It is set
  /// *before* the write so a status-1 frame that arrives while the write
  /// is still on the wire is already adopted. Null means no App stop is
  /// waiting.
  DateTime? _appStopRequestedAt;

  /// Device token that replaced an App stop still awaiting status 0.
  ///
  /// The `0x18/82` status-1 and `1A06` adoption sites check it so one App stop
  /// can only be adopted once (the second site is a no-op).
  int? _stopDeviceTakeToken;

  /// Whether a realtime `done` for [take] may still retire it.
  ///
  /// An active stream is still running and will deliver its own final. A
  /// projection overwritten by another token's final may hide this take's
  /// stream, so a foreign token cannot prove this take is over. A long-paused
  /// take ended its stream with its own token (or never had one), so status 0
  /// is its terminal proof and no later `done` can retire it.
  bool _appTakeAwaitsRealtimeDone(_AppTake take) {
    if (realtimeState.active) return true;
    final token = realtimeState.takeToken;
    return token != null && token != take.token;
  }

  /// Ends the App-stop wait and its adoption latch.
  void _clearAppStopWait() {
    _appStopRequestedAt = null;
    _stopDeviceTakeToken = null;
  }

  bool get _appStopAwaitingStatus0 => _appStopRequestedAt != null;

  /// App take captured at the start of [resumeRecord].
  ///
  /// A status-1 frame (`0x18/0x82` ACK or `1A06`) can arrive while the resume
  /// is still awaiting the BLE write/re-arm. After a reconnect the wire status
  /// is back to 0, so without this marker the frame would look like a new take
  /// and call `_beginNewLiveSession()`. Identity is checked against `_appTake`
  /// after the take bookkeeping of `_applyRecordStatus`, so a genuinely
  /// different device take (its token is dropped there) still opens a new
  /// session.
  _AppTake? _resumePendingTake;

  /// Device ids from the moment `0x18/82 01` was accepted until a definitive
  /// stop or take boundary proves the device take is closed.
  ///
  /// Unlike `_appTake`, this latch survives the long-pause final that drops the
  /// in-memory take and a passive BLE drop. It is stored per device: a paused
  /// or reconnected App take on recorder A may still be open there, while
  /// recorder B's own take and status-0 proof must neither overwrite nor clear
  /// A's unresolved latch. A null entry is an unknown-owner wildcard.
  final Set<String?> _appDeviceTakeOpenDevices = <String?>{};

  /// The App take dropped by a long-pause final; kept only to rebuild the
  /// paused take for resume / stop after a reconnect or an idle poll.
  _AppTake? _pausedAppTakeMemo;

  /// True while the current device may still hold an App-initiated take open.
  bool get _appDeviceTakeOpenForCurrentDevice =>
      _appDeviceTakeOpenDevices.contains(_currentDeviceId) ||
      _appDeviceTakeOpenDevices.contains(null);

  void _markAppDeviceTakeOpen({String? deviceId}) {
    _appDeviceTakeOpenDevices.add(deviceId ?? _currentDeviceId);
  }

  void _clearAppDeviceTakeOpen() {
    _appDeviceTakeOpenDevices.clear();
  }

  /// A stop proof from another device must not clear this device's latch.
  void _clearAppDeviceTakeOpenForCurrentDevice() {
    _appDeviceTakeOpenDevices.remove(_currentDeviceId);
    _appDeviceTakeOpenDevices.remove(null);
  }

  /// Serialises `resumeRecord` so two concurrent calls cannot both write `01`.
  bool _resumeInFlight = false;

  /// Acknowledge gate opened while an App start/resume `01` is on the wire.
  ///
  /// Status-1 frames (`0x18/0x82` ACK or `1A06`) arriving before our `01` is
  /// acknowledged are deferred: they cannot mint a device take before the App
  /// token exists. On success the deferred frames replay against the new App
  /// identity; on failure they replay as device/background frames. A status-0
  /// proof tombstones a resume gate so a late ACK/announcement cannot revive
  /// it; a start gate stays open so a successful `01` still owns a stoppable
  /// take (its deferred recording frames are cleared at the stop proof).
  _StartAckGate? _startAckGate;
  int _startAckGeneration = 0;

  /// Self-test attempts whose start timeout already fired; their late start
  /// continuation must not send `01`, mint a token, or start ASR. Attempt ids
  /// are monotonic, so a retry can never clear an older attempt's tombstone.
  final Set<int> _cancelledSelfTestAttempts = <int>{};

  _StartAckGate _openStartAckGate({required bool isResume}) {
    final gate = _StartAckGate(
      isResume: isResume,
      generation: ++_startAckGeneration,
      deviceId: _currentDeviceId,
    );
    _startAckGate = gate;
    return gate;
  }

  bool _startAckGateLive(_StartAckGate gate) =>
      identical(_startAckGate, gate) && !gate.tombstoned;

  /// Whether an App `01` that was on the wire or returned success may have
  /// opened a device take even though its gate is no longer live.
  ///
  /// A write that failed while still connected never reached the device and
  /// stays unlatchable. A successful write, or one that was already on the
  /// wire when the link dropped, is treated fail-closed: the device may hold
  /// the take, so exit/stop must still be able to send `00` after reconnect.
  /// Explicit teardown/dispose stays authoritative and does not re-arm it.
  void _preserveUncertainAppStartOnWire(
    _StartAckGate gate, {
    required bool sent,
  }) {
    if (_disposed || gate.tornDown) return;
    final mayHaveReachedDevice =
        sent ||
        (gate.wireStarted && (gate.linkDropped || _wireBroken));
    if (!mayHaveReachedDevice) return;
    _markAppDeviceTakeOpen(deviceId: gate.deviceId ?? _currentDeviceId);
  }

  /// Closes the gate after a constraining status-0 for a start.
  void _clearDeferredRecordingFrames(_StartAckGate gate) {
    gate.deferred.removeWhere((frame) => frame.status == 1);
  }

  void _closeStartAckGateAndReplay(_StartAckGate gate) {
    if (!identical(_startAckGate, gate)) return;
    _startAckGate = null;
    if (gate.tombstoned || _disposed) return;
    final deferred = List<_DeferredRecordStatus>.of(gate.deferred);
    gate.deferred.clear();
    for (final frame in deferred) {
      if (_disposed) return;
      _applyRecordStatus(
        frame.status,
        fileId: frame.fileId,
        durationSec: frame.durationSec,
        source: frame.source,
        isResume: frame.isResume,
        rxSeq: frame.rxSeq,
      );
    }
  }

  void _tombstoneStartAckGate() {
    final gate = _startAckGate;
    if (gate == null) return;
    gate.tombstoned = true;
    gate.deferred.clear();
    _startAckGeneration++;
  }

  void _discardStartAckGate({bool linkDropped = false, bool tornDown = false}) {
    final gate = _startAckGate;
    if (gate != null) {
      if (linkDropped) gate.linkDropped = true;
      if (tornDown) gate.tornDown = true;
      gate.tombstoned = true;
      gate.deferred.clear();
    }
    _startAckGate = null;
    _startAckGeneration++;
  }

  bool _selfTestAttemptCancelled(int? attempt) =>
      attempt != null && _cancelledSelfTestAttempts.contains(attempt);

  /// Rebuilds the paused App take for resume/stop when the long-pause final or
  /// an idle poll already dropped the in-memory `_AppTake`.
  _AppTake? _pinPausedAppTake(int? fileIdHint) {
    final existing = _appTake;
    if (existing != null) return existing;
    final token = _takeToken;
    if (token == null || token <= 0) return null;
    final memo = _pausedAppTakeMemo;
    if (memo != null && memo.token == token) {
      if (memo.fileId == null && fileIdHint != null && fileIdHint > 0) {
        memo.fileId = fileIdHint;
      }
      if (memo.announcedFileId == null && memo.fileId != null) {
        memo.announcedFileId = memo.fileId;
      }
      return memo;
    }
    final stored = _takeIdentity.identityForToken(token);
    if (stored != null && stored.owner == TakeOwner.app && stored.token == token) {
      final take = _AppTake(
        startedAt: stored.startedAt,
        preStartIds: Set<int>.of(stored.preStartIds),
        token: token,
      );
      final hint =
          stored.fileId ?? ((fileIdHint != null && fileIdHint > 0) ? fileIdHint : null);
      take.fileId = hint;
      take.announcedFileId = hint;
      take.fileIdWasPreExisting = stored.fileIdWasPreExisting;
      take.identityUnproven = stored.identityUnproven;
      take.paused = true;
      return take;
    }
    return null;
  }

  void _applyRecordStatus(
    int status, {
    int? fileId,
    int? durationSec,
    String source = '',
    bool isResume = false,
    int? rxSeq,
  }) {
    final gate = _startAckGate;
    if (gate != null && source != 'app_start' && source != 'app_resume') {
      if (status == 1) {
        if (!gate.tombstoned) {
          gate.deferred.add(
            _DeferredRecordStatus(
              status: status,
              fileId: fileId,
              durationSec: durationSec,
              source: source,
              isResume: isResume,
              rxSeq: rxSeq,
            ),
          );
        }
        return;
      }
      if (status == 0) {
        if (gate.isResume) {
          // A resume must never be revived by a late ACK after a stop proof.
          _tombstoneStartAckGate();
        } else {
          // A start `01` already on the wire may still open the take after an
          // older stop proof. Drop recording frames queued before that proof
          // but keep the gate live so a successful write still registers the
          // App take and its stoppable latch.
          _clearDeferredRecordingFrames(gate);
        }
      }
    }
    if (!_settingsReady) {
      unawaited(
        _settingsLoaded.then((_) {
          if (!_disposed) {
            _applyRecordStatus(
              status,
              fileId: fileId,
              durationSec: durationSec,
              source: source,
              isResume: isResume,
              rxSeq: rxSeq,
            );
          }
        }),
      );
      return;
    }
    // Any stop proof clears the unresolved take before the duplicate-duration
    // early return below can swallow it. Owner-checked: a stop for device B
    // must not clear device A's flag. It also ends every cold-start arm and
    // pending App-stop wait from the take that just stopped.
    if (status == 0) {
      final appTakeOwnerMatches =
          _appDeviceTakeOpenDevices.isEmpty ||
          _appDeviceTakeOpenDevices.contains(null) ||
          _appDeviceTakeOpenDevices.contains(_currentDeviceId);
      _clearAppDeviceTakeOpenForCurrentDevice();
      if (appTakeOwnerMatches) _pausedAppTakeMemo = null;
      _clearDeviceTakeMayBeOpenForCurrentDevice();
      _disarmColdKick();
      _clearAppStopWait();
      // A stop proof ends any background sink this attempt opened.
      _clearAttemptBackgroundSink();
    }
    // A recording report for a file id that still has a delete candidate
    // during the pre-start drain means the device is using that file (or
    // reused the id). Drop the intent fail closed.
    if (status == 1) _discardDeleteCandidateReusedByTake(fileId);
    final wasRecording = recording;
    final prevWire = _recordWireStatus;
    final active = status == 1;
    final retargetFile = active && fileId != null && fileId > 0;
    // Set when the status-1 frame below mints a new device-boundary take.
    // That take is real even when the generic wire-status no-op return would
    // swallow it, so the return must still request its inventory.
    var deviceBoundaryTake = false;

    // ── status 2: App pause vs a late pause from the previous take ──────
    // `0x18/82` carries no file id. A pause this App did not request (or its
    // own echo, recorded in `_appPauseEpoch`) is only a *claim*: confirm it
    // after a settle beat with no audio arriving. Otherwise a duplicate pause
    // from take A would latch `paused` on the freshly started take B.
    if (status == 2) {
      final appOwnedPause =
          source == 'app_pause' ||
          source == 'pause_claim' ||
          _appPauseEpoch == _takeEpoch;
      if (!appOwnedPause) {
        if (!recording || recordingPaused) return;
        _armPauseClaim();
        return;
      }
    } else {
      _cancelPauseClaim();
      if (status == 1) _appPauseEpoch = -1;
    }

    // A take that cannot be this App's current take supersedes the 2 s stop
    // fallback armed by `stopRecord()` (its generation captures the old take).
    final boundTakeId = _appTake?.fileId;
    final currentFileId = _currentRecording?.fileId;
    final newTake =
        active &&
        source != 'app_resume' &&
        ((source == 'app_start') ||
            (_appTake != null && _appTake!.appStopRequested) ||
            (fileId != null &&
                fileId > 0 &&
                ((boundTakeId != null && boundTakeId != fileId) ||
                    (currentFileId != null && currentFileId != fileId))));

    // The short command ACK can arrive before the full stop-status frame.
    // Keep the late duration without repeating stop side effects.
    if (status == 0 &&
        durationSec != null &&
        durationSec > 0 &&
        !recording &&
        prevWire == 0) {
      // A duplicate duration frame is still a stop proof: a cold-start arm
      // from this take must not survive it, and the file it stopped must be
      // pre-start for the next take.
      _disarmColdKick();
      _takeLiveEvidenceEpoch = -1;
      _lastStoppedFileId =
          fileId ??
          _appTake?.fileId ??
          _deviceReportedFileId ??
          realtimeState.fileId ??
          _currentRecording?.fileId ??
          _lastStoppedFileId;
      // The duplicate UI beat is suppressed, but the take bookkeeping is not:
      // a paused session (or a device-key stop) must still be cleared here,
      // otherwise the paused lock and the menu stay stuck forever.
      final take = _appTake;
      if (take != null && !take.appStopRequested) {
        // Device-key stop: the take was not ended by this App, keep the file.
        _dropAppTakeForDeviceBoundary(
          reason: 'device-key stop',
          fileId: fileId ?? take.fileId,
        );
      } else if (take != null && !_appTakeAwaitsRealtimeDone(take)) {
        // A long-paused take whose stream already ended has no later `done`
        // to retire it; status 0 is the terminal proof.
        _dropAppTake(
          reason: 'status 0 for App stop without an active stream',
          phase: TakePhase.finalized,
          fileId: fileId ?? take.fileId,
        );
      } else if (take == null && _takeToken != null) {
        _finishOrphanToken(_takeToken!);
      }
      _currentRecording?.paused = false;
      _currentRecording?.finalizing = realtimeState.active;
      if (info != null && info!.recording) {
        info = info!.copyWith(recording: false);
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
      }
      if (realtimeState.active) _realtime.onRecordingStopped();
      // The finalized take must become visible to the Files tab and to
      // `_autoTransferMissingFiles`; this duplicate-duration path used to
      // return before the sibling stop branch's inventory/state sync.
      if (connected) {
        unawaited(_requestFileList('status0', coalesce: false));
      }
      // A candidate held by `currentlyRecording` is now unblocked; the device
      // never sends another trigger for it.
      _reschedulePendingDeviceDeletes();
      statusMessage = '已停止录音（${durationSec}s）';
      notifyListeners();
      return;
    }
    // App-take bookkeeping is monotonic: pause/interruption are never cleared,
    // and a stop the App did not request discards the token outright.
    if (status == 2) {
      _appTake?.paused = true;
      final pausedTake = _appTake;
      final pausedToken = pausedTake?.token ?? _takeToken;
      if (pausedToken != null) {
        final pausedOwner = pausedTake != null
            ? TakeOwner.app
            : _ownerForToken(pausedToken);
        final storedPaused = _takeIdentity.identityForToken(pausedToken);
        // An App take names its *own* file. `_deviceReportedFileId` is the
        // device's transport observation and a late list page may still point
        // it at the previous take's file; binding this token to that id would
        // poison the journal (unproven file conflict) and let the pause inherit
        // the old file's advisory duration. A device/background session (no
        // App take) binds the file its own journal row already named, which the
        // raw report may have overwritten. An orphan App token keeps the
        // historical raw fallback: App semantics are unchanged.
        final fallbackFileId = pausedOwner == TakeOwner.app
            ? _deviceReportedFileId
            : (storedPaused?.fileId ?? _deviceReportedFileId);
        _journalTake(
          token: pausedToken,
          owner: pausedOwner,
          phase: TakePhase.paused,
          fileId: pausedTake == null
              ? fallbackFileId
              : (pausedTake.fileId ?? pausedTake.announcedFileId),
          startedAt: pausedTake?.startedAt ?? storedPaused?.startedAt,
          preStartIds: pausedTake?.preStartIds ?? const <int>{},
          fileIdWasPreExisting: pausedTake?.fileIdWasPreExisting ?? false,
          identityUnproven: pausedTake?.identityUnproven ?? false,
        );
      }
    } else if (status == 0) {
      // Capture the file this stop proof names before the raw cache is
      // cleared: the next cold/device take must treat it as pre-start even
      // when its RTC timestamp is still inside the clock-skew tolerance.
      _lastStoppedFileId =
          fileId ??
          _appTake?.fileId ??
          _deviceReportedFileId ??
          realtimeState.fileId ??
          _currentRecording?.fileId ??
          _lastStoppedFileId;
      final take = _appTake;
      if (take != null && !take.appStopRequested) {
        // Device-key stop: the take was not ended by this App, keep the file.
        _dropAppTakeForDeviceBoundary(
          reason: 'device-key stop',
          fileId: fileId ?? take.fileId,
        );
      } else if (take != null) {
        // The App asked to stop. This is a terminal proof even if the 1A0A
        // done is lost, but only a later `done` may queue a delete candidate.
        // A long-paused take already ended its stream, so no `done` will
        // retire it: drop its identity/token here. An active stop keeps the
        // take for `_handleRealtimeDoneForDeviceDelete`.
        if (_appTakeAwaitsRealtimeDone(take)) {
          _journalTake(
            token: take.token,
            owner: TakeOwner.app,
            phase: TakePhase.finalized,
            fileId: fileId ?? take.fileId,
            startedAt: take.startedAt,
            preStartIds: take.preStartIds,
            fileIdWasPreExisting: take.fileIdWasPreExisting,
            identityUnproven: take.identityUnproven,
          );
        } else {
          _dropAppTake(
            reason: 'status 0 for App stop without an active stream',
            phase: TakePhase.finalized,
            fileId: fileId ?? take.fileId,
          );
        }
      } else if (_takeToken != null) {
        _finishOrphanToken(_takeToken!);
      }
      _deviceReportedFileId = null;
      // The duration was observed for that file only; it must not survive as
      // a candidate for the next take (see [_resetDeviceDeleteSession]). The
      // identity file id and any binding time end with the take.
      _clearTransportObservation();
    } else if (active && source != 'app_start') {
      // A recording that starts without this App's start command is a new,
      // device-key/other-host take. If it reports a different file than the
      // one already pinned to the App take, that token can never belong to it
      // (a lost 1A0A must not let this take inherit `appStopRequested`).
      // An *unbound* token is left alone: the App's own 1A06 also arrives with
      // source != app_start, and only the realtime `active` state may bind it.
      final take = _appTake;
      if (take != null) {
        // The 1A06 after app_start names the file this start created. Record
        // it before any stale resumed stream becomes live, so a background
        // pre-start file cannot retire the take (see
        // `_bindAppTakeOnRealtimeActive`).
        if (source == '1A06') {
          _recordAnnouncedFileForAppTake(fileId, rxSeq: rxSeq);
        }
        final boundId = take.fileId;
        if (boundId != null &&
            fileId != null &&
            fileId > 0 &&
            fileId != boundId) {
          // Snapshot before the App take is dropped: its pre-start inventory
          // and current file are pre-start ids of the device take replacing
          // it. The one-shot arm is unnecessary here (this frame names the
          // new file), but the ledger keeps them for a later page.
          final preStartIds = _coldPreStartSnapshot();
          _dropAppTakeForDeviceBoundary(
            reason: 'new device take $fileId (App take $boundId)',
            fileId: fileId,
          );
          // A new take is a new transport observation; the previous take's
          // duration must never become this token's high-water mark.
          _clearTransportObservation();
          _takeToken = _mintDeviceToken(
            owner: TakeOwner.device,
            preStartIds: preStartIds,
          );
          _journalTake(
            token: _takeToken!,
            owner: TakeOwner.device,
            phase: TakePhase.starting,
            fileId: fileId,
          );
          // The mint above is a real new take: the previous take's pause
          // claim, live-evidence latch and App-stop fallback end with it.
          _resetTakeScopedLatches();
        } else if (take.appStopRequested) {
          // Snapshot before the App take is dropped. The arm is one-shot, so
          // the same set is also written to the per-token ledger.
          final preStartIds = _coldPreStartSnapshot(
            extra: <int?>[boundId, take.announcedFileId],
          );
          _dropAppTakeForDeviceBoundary(
            reason: 'new device take after App stop',
            fileId: fileId ?? boundId,
          );
          _clearTransportObservation();
          _takeToken = _mintDeviceToken(
            owner: TakeOwner.device,
            preStartIds: preStartIds,
          );
          final deviceToken = _takeToken!;
          _journalTake(
            token: deviceToken,
            owner: TakeOwner.device,
            phase: TakePhase.starting,
            fileId: fileId ?? boundId,
          );
          // This branch replaces the App take with a new device take. The
          // previous take's pause claim, live-evidence latch and 2 s App-stop
          // fallback must not survive it (the early return below would skip
          // the shared new-take reset).
          _resetTakeScopedLatches();
          // The generic no-op return below would also skip the normal request
          // path. Arm exactly this take's autoRealtime inventory, and treat
          // every id known before the new take as pre-start: the device may
          // still name the old file while its RTC timestamp is inside the
          // skew tolerance.
          _deviceColdKickArm = _DeviceColdKickArm(
            token: deviceToken,
            owner: TakeOwner.device,
            armedAt: _deleteClock.elapsed,
            takeStartedAt: _now(),
            preStartIds: preStartIds,
          );
          deviceBoundaryTake = true;
        }
      } else {
        // 1A06-first: the device take may announce its file before the
        // `0x18/82` status 1. The same adoption applies, but a file this App
        // already knew (its just-stopped file, the old session's file, or the
        // current report) is not proof of a new take; the RTC gate uses the
        // stop request time, the earliest possible start of this take.
        final stopRequestedAt = _appStopRequestedAt;
        if (fileId != null &&
            fileId > 0 &&
            stopRequestedAt != null &&
            _takeToken != _stopDeviceTakeToken &&
            !isResume &&
            !_appClaimsFile(fileId) &&
            fileId != _lastStoppedFileId &&
            fileId != _currentRecording?.fileId &&
            fileId != _deviceReportedFileId &&
            _fileIdFitsTakeStart(fileId, stopRequestedAt)) {
          _adoptDeviceTakeAfterAppStop(
            fileId: fileId,
            startedAt: stopRequestedAt,
          );
          deviceBoundaryTake = true;
        }
      }
    }
    // A device take starts while this App's stop is still awaiting its
    // status 0. A probe-timeout App start has no `_AppTake`, so the ordinary
    // `appStopRequested` boundary above cannot classify this frame; it would
    // no-op below and the 2 s fallback armed by `stopRecord()` would stop the
    // new take. `0x18/82 01` carries no file id, so only this independent wait
    // marker (plus `prevWire != 0`, which keeps a genuine cold start on the
    // `startsNewSession` path) can tell it apart from a duplicate ACK.
    final stopRequestedAt = _appStopRequestedAt;
    if (!deviceBoundaryTake &&
        active &&
        status == 1 &&
        fileId == null &&
        source == '0x18/0x82' &&
        _appTake == null &&
        _appStopAwaitingStatus0 &&
        stopRequestedAt != null &&
        prevWire != 0 &&
        !isResume &&
        _takeToken != _stopDeviceTakeToken) {
      _adoptDeviceTakeAfterAppStop(fileId: null, startedAt: stopRequestedAt);
      deviceBoundaryTake = true;
    }
    // Skip no-ops; still apply when a new live file id must retarget realtime,
    // when the cached device-info recording bit is stale, or when a status-0
    // must clear a paused take. After a reconnect `_recordWireStatus` is 0, so
    // a duration-less stop frame (`00`, or the App's lost-notification
    // fallback) would otherwise be indistinguishable from a no-op and leave
    // `recordingPaused` stuck forever.
    final needsStopSync =
        status == 0 &&
        ((_currentRecording?.paused ?? false) || (info?.recording ?? false));
    if (recording == active &&
        !retargetFile &&
        status == prevWire &&
        !needsStopSync) {
      if (deviceBoundaryTake) {
        // The frame minted a new device take above, but this no-op return
        // would skip the normal request path below. The arm set with the mint
        // gates the response, so an old/background file can never kick it.
        unawaited(
          _maybeStartAutoRealtime(reason: 'device_start_after_app_stop'),
        );
      }
      return;
    }
    recording = active;
    _recordWireStatus = status;
    // A take that is already open — device key, another host, or our own start
    // — satisfies the user's intent and supersedes a queued start.
    if (active || status == 2) _clearQueuedStart();
    // Keep DeviceInfoModel bit aligned so later device-info packets don't re-stick UI.
    if (info != null && info!.recording != active) {
      info = info!.copyWith(recording: active);
      lastKnownInfo = info;
      _lastKnownInfoDeviceId = _infoDeviceId;
    }

    if (active) {
      // New take after a full stop (not pause→resume): start a new session.
      // `isResume` is explicit because a reconnect resets `_recordWireStatus`
      // to 0 while the take stays open (paused) on the device; a resume then
      // must not be mistaken for a fresh take.
      //
      // A status-1 frame that races our own resume (arriving while
      // `resumeRecord` still awaits the BLE write/re-arm) is caught by the
      // pinned take: after the bookkeeping above, the App take is either still
      // the one being resumed, or it was dropped because the frame described a
      // different file (a real new take — that one still opens a session).
      final resumingOwnTake =
          _resumePendingTake != null && identical(_resumePendingTake, _appTake);
      final startsNewSession =
          (prevWire == 0 && !isResume && !resumingOwnTake) ||
          source == 'app_start';
      // A device-key take that starts while the App's stop is still awaiting
      // its status 0 (`prevWire == 1`) must still invalidate that stop's 2 s
      // fallback; otherwise the fallback would stop this newer take.
      if (newTake && !startsNewSession) _stopFallbackGeneration++;
      if (startsNewSession) {
        if (source != 'app_start') {
          if (_appClaimsFile(fileId)) {
            // The frame belongs to this App take (or a restored one): keep the
            // App token instead of minting a device identity.
            final take = _appTake;
            final restored = _restoredTake;
            if (take != null) {
              _takeToken = take.token;
            } else if (restored != null && _takeToken == restored.token) {
              _takeToken = restored.token;
            }
            _resumeHint = null;
            // This is an App/restored take, not the device-key cold path.
            _deviceColdKickArm = null;
          } else {
            // A take this App did not start (device key, another host, or a
            // reconnect without an explicit resume) has no App take identity.
            // A negative device token makes the next live start `fresh`
            // instead of appending to a previous take's local file.
            // Snapshot first: the mint clears the previous cold arm.
            final preStartIds = _coldPreStartSnapshot();
            _clearTransportObservation();
            _takeToken = _mintDeviceToken(
              owner: TakeOwner.device,
              preStartIds: preStartIds,
            );
            _resumeHint = null;
            _restoredTake = null;
            _journalTake(
              token: _takeToken!,
              owner: TakeOwner.device,
              phase: TakePhase.starting,
              fileId: fileId,
            );
            // A device key start carries no file id. Arm exactly this take's
            // autoRealtime inventory to supply the first file; a start that
            // already named a file has its own live entry and needs no
            // fallback. Both orders use the same pre-start snapshot.
            _deviceColdKickArm = fileId == null
                ? _DeviceColdKickArm(
                    token: _takeToken!,
                    owner: TakeOwner.device,
                    armedAt: _deleteClock.elapsed,
                    takeStartedAt: _now(),
                    preStartIds: preStartIds,
                  )
                : null;
            stderr.writeln(
              '[MicMode] new device take ${fileId ?? "-"}: mint token '
              '${_takeToken!}',
            );
          }
        }
        _beginNewLiveSession();
      }
      if (fileId != null && fileId > 0) {
        // The advisory duration is paired with the file it was reported for.
        // A report that names a different file starts a new observation; the
        // next list refreshes the duration. Keeping the old value would make
        // this new take inherit the previous take's duration. The gated
        // identity and binding time belong to the same observation.
        // A frame that names the file also ends the cold-start fallback: the
        // take no longer needs an inventory to supply its first file.
        _disarmColdKick();
        if (_deviceReportedFileId != fileId) _clearTransportObservation();
        _deviceReportedFileId = fileId;
        // Only the device's own `1A06` proves this take already has a file
        // before its first live edge. The cold autoRealtime kick binds
        // `_currentRecording` earlier, so it must not set this marker.
        final namedToken = _takeToken;
        if (source == '1A06' &&
            namedToken != null &&
            _ownerForToken(namedToken) == TakeOwner.device) {
          _takeStatusNamedToken = namedToken;
          _takeStatusNamedFileId = fileId;
        }
        // A status frame naming a file this take owns is the device's current
        // report for this take. A replayed/foreign id (not owned) must not
        // become identity evidence, so it cannot veto the take's own resume.
        if (_takeOwnsTransportFile(fileId)) {
          _setIdentityReportedFile(fileId);
        }
      }
      _bindCurrentRecording(fileId: fileId);
      _currentRecording?.paused = false;
      statusMessage = fileId != null && fileId > 0 ? '录音中 · 文件 $fileId' : '录音中';
      // The current recording always streams live over BLE — the PCM tap and
      // the device-delete guard need it. `autoRealtime` ("自动传输") only gates
      // catching up on already-finished, un-exported recordings (see
      // _autoTransferMissingFiles).
      if (!isWifiExportSession) {
        if (fileId != null && fileId > 0) {
          _requestLiveStart(fileId);
        } else {
          unawaited(
            _maybeStartAutoRealtime(
              reason: source.isEmpty ? 'record_status' : source,
            ),
          );
        }
      }
    } else {
      _currentRecording?.paused = status == 2;
      _currentRecording?.finalizing = status == 0 && realtimeState.active;
      final label = status == 2 ? '已暂停' : '已停止录音';
      if (durationSec != null && durationSec > 0) {
        statusMessage = '$label（${durationSec}s）';
      } else {
        statusMessage = label;
      }
      // Deliberately no delete enqueue here: I5 only trusts the realtime
      // `done` final. Status 0 alone (key stop, lost 1A0A, pause) never
      // deletes, and `_handleRealtimeDoneForDeviceDelete` owns the single
      // enqueue path.
      if (wasRecording || realtimeState.active) {
        // status 2 is a device-confirmed pause: its settle must not be
        // journaled as a superseded take. status 0 stays a real stop.
        _realtime.onRecordingStopped(paused: status == 2);
      }
      // Refresh inventory after hardware/app stop so Files tab shows the clip.
      // A non-coalescing generation is required: the stop may have created a
      // file that an already-running list cannot contain.
      if (status == 0 && connected) {
        unawaited(_requestFileList('status0', coalesce: false));
        // A candidate held while the take looked live is now re-evaluated;
        // waiting for the inventory is not required by the policy (a missing
        // manifest only holds it again) and the next trigger may never come.
        _reschedulePendingDeviceDeletes();
      }
    }
    debugPrint(
      '[Record] status=$status active=$active src=$source '
      'fileId=$fileId was=$wasRecording',
    );
    notifyListeners();
  }

  /// Verify a non-App `status 2` before letting it pause the current take.
  ///
  /// The frame carries no file id, so a duplicate pause from the previous take
  /// arrives looking exactly like a real one. A real pause is followed by a
  /// silent transport (no new slices); any byte progress cancels the claim
  /// (see [_onRealtimeState]). The timer is also bound to the take epoch so a
  /// new take started within the window is never paused by the old frame.
  /// "Live evidence" means bytes from this take, never merely a requested live
  /// start: an autoRealtime page can kick while the sink is still empty, and
  /// that is exactly the stale-`02` case this claim must ignore.
  void _armPauseClaim() {
    final epoch = _takeEpoch;
    // Snapshot at arm time: a `1A06` that arrives inside the settle window
    // must not retroactively authorize this `02`. `_currentRecording`
    // is already bound by the cold autoRealtime kick, so the named marker is
    // the only proof that this take had a file when the pause was received.
    final takeAlreadyHasFile =
        _takeToken != null &&
        _currentRecording?.fileId != null &&
        _takeStatusNamedToken == _takeToken &&
        _takeStatusNamedFileId != null;
    _cancelPauseClaim();
    final sync = _realtime.state;
    _pauseClaimBytes = _realtimeStateBelongsToCurrentTake(sync)
        ? sync.bytesReceived
        : 0;
    _pauseClaimTimer?.cancel();
    _pauseClaimTimer = Timer(pauseClaimSettle, () {
      _pauseClaimTimer = null;
      if (_disposed || epoch != _takeEpoch) return;
      if (!recording || recordingPaused) return;
      if (realtimeState.bytesReceived > _pauseClaimBytes) return;
      // R3: a status 2 with no live evidence for this take is only a late
      // duplicate (cold start with no live stream, or an inventory-rejected
      // start). Ignore it and wait for 1A0A/status 0 instead of latching
      // `paused`, which would permanently drop the auto-delete candidate.
      //
      // R28f exception: a *device* take may be paused between its 1A/06 file
      // announcement and the completion of this App's 1A/07 live start (a
      // held/slow file-key session). In that window the target is still in
      // flight for this take and no sink was ever published; that pause is
      // real and must be journaled as paused/unproven, otherwise the next
      // continue would append a same-id export. A start that already
      // completed (active sink, still zero bytes) keeps the R3 rule, and App
      // takes keep it too: their 0-byte take must never inherit a stale `02`
      // from the previous take. A cold take that was only bound by the
      // autoRealtime kick has no 1A06 naming and therefore never qualifies.
      final pauseClaimHasPendingStart =
          takeAlreadyHasFile &&
          _takeToken != null &&
          _ownerForToken(_takeToken!) == TakeOwner.device &&
          _liveStartInFlightFileId != null &&
          _liveStartInFlightToken == _takeToken &&
          !realtimeState.active;
      if (_takeLiveEvidenceEpoch != _takeEpoch &&
          !pauseClaimHasPendingStart) {
        return;
      }
      _applyRecordStatus(2, source: 'pause_claim');
    });
  }

  void _cancelPauseClaim() {
    _pauseClaimTimer?.cancel();
    _pauseClaimTimer = null;
    _pauseClaimBytes = 0;
  }

  /// Re-arm the auto-delete flush from an external transition that may have
  /// unblocked a held candidate (idle status, completed inventory, reconnect,
  /// manual retry). A held candidate's own retry ladder may already be
  /// exhausted, so these transitions must reset it — otherwise the candidate
  /// is parked forever with no timer.
  void _reschedulePendingDeviceDeletes() {
    if (_disposed ||
        !autoDeleteDeviceRecordings ||
        _pendingDeviceDeletes.isEmpty ||
        !connected ||
        !_ble.isConnected ||
        recording ||
        recordingPaused ||
        // The pre-start drain owns the candidates for this window; a timer
        // here would race its own fresh-manifest decision.
        _takeStartInProgress ||
        _startRecordInFlight ||
        _startAckGate != null) {
      return;
    }
    _scheduleDeviceDeleteFlush();
  }

  /// Resolve current recording file id and start BLE realtime stream.
  /// Not gated by `autoRealtime` — the current recording always streams live so
  /// the PCM tap and the device-delete guard see every frame, regardless of the
  /// backlog-transfer setting.
  Future<void> _maybeStartAutoRealtime({required String reason}) async {
    if (!connected || !_ble.isConnected) return;
    if (isWifiExportSession) return;
    final recordingNow = recording || info?.recording == true;
    if (recordingNow) await _yieldAutoTransfer();

    if (!encryptReady) {
      final ok = await establishEncryptSession();
      if (!ok) {
        statusMessage = '录音暂时无法解密，请重新连接设备后重试';
        errorMessage = '设备未就绪，无法接收实时录音';
        notifyListeners();
        return;
      }
    }

    // Prefer list-with-end-time: includes currentTransportTimestamp. A
    // non-coalescing generation guarantees the timestamp is not read from a
    // list that predates this recording.
    try {
      await _requestFileList('autoRealtime', coalesce: false);
    } catch (e) {
      debugPrint('[Realtime] listFiles failed: $e');
    }
    // The list request above reports its own progress ('正在获取录音列表…').
    // Only claim the status while that progress — or the recording state this
    // arm belongs to — is still what the user sees: a bind/unbind/delete ACK
    // that landed while the request was in flight must not be overwritten by
    // a late hint from a take that has since been superseded.
    final currentStatus = statusMessage ?? '';
    final stillArming =
        currentStatus.startsWith('正在获取录音列表') ||
        currentStatus == '录音中' ||
        currentStatus.startsWith('录音中 · ');
    if (stillArming) {
      // Packet handler will call _kickRealtimeFromFileList when list arrives.
      statusMessage = recordingNow ? '实时传输：等待当前录音文件…' : '正在检查未导出录音…';
      notifyListeners();
    }
    debugPrint('[Realtime] arm auto stream ($reason)');
  }

  void _kickRealtimeFromFileList(OfflineFileList list, {_FileListRun? run}) {
    if (!connected) return;
    if (isWifiExportSession) return;
    if (!recording && info?.recording != true) return;

    final curr = list.currentTransportTimestamp;
    final observedAt = _deleteClock.elapsed;
    final guardBefore = _currentTakeKickGuardId();
    if (curr != null && curr > 0 && guardBefore != null && curr < guardBefore) {
      // The page names an older file than the one this take already owns or
      // is starting. Do not even record it as an observation: the raw cache
      // must not be pointed back at the previous take's file.
      stderr.writeln(
        '[MicMode] skip stale transport page $curr: current take guard '
        '$guardBefore',
      );
      return;
    }
    if (curr != null &&
        curr > 0 &&
        run == null &&
        !_coldTakePageMayKick(curr)) {
      // A generation-less page naming a file from before this cold take (or
      // the App take it replaced) must not be started: it would consume the
      // one-shot cold arm and open a sink for a background file.
      stderr.writeln(
        '[MicMode] skip cold-start page $curr: not plausible for this take',
      );
      return;
    }
    if (curr != null && curr > 0) {
      // A requested list is stamped with its request generation; its
      // *execution* time is the binding boundary: an autoRealtime request
      // issued at app_start may wait behind the previous generation and its
      // response arrives after this take's live edge. Token/epoch gates below
      // keep a page requested for a previous take out. An unsolicited `1A/0E`
      // page has no request, so it is judged at handling time.
      _recordTransportObservation(
        fileId: curr,
        duration: list.currentTransportDuration,
        startedAtElapsed: run?.startedAtElapsed ?? observedAt,
        transportEpoch: run?.transportEpoch ?? _transportReportEpoch,
        connectionEpoch: run?.connectionEpoch ?? _connectionEpoch,
        deviceId: run?.deviceId ?? _currentDeviceId,
      );
    }
    if (run != null && !_fileListRunMayKick(run, list)) {
      // A generation issued before this take was bound, or one that belongs
      // to the previous take/link, may name the old file. Starting it would
      // supersede the new take's live sink.
      stderr.writeln(
        '[MicMode] skip live start from stale list ${run.generation}: '
        'epoch ${run.transportEpoch}/$_transportReportEpoch',
      );
      return;
    }
    int? fileId;
    if (curr != null && curr > 0) {
      fileId = curr;
    } else if (recording || info?.recording == true) {
      // Fall back to newest offline entry (often the live file once listed).
      if (list.files.isNotEmpty) {
        final newest = list.files.first.fileId;
        if (_pendingDeviceDeletes.containsKey(newest)) {
          // No current-transport field: the newest row may be the previous
          // take's file that still has a pending delete. Opening it fresh
          // would quarantine the very local copy the delete proof needs.
          stderr.writeln(
            '[MicMode] skip fallback live start for $newest: pending delete',
          );
          return;
        }
        fileId = newest;
      }
    }

    if (fileId == null || fileId <= 0) {
      if (recording || info?.recording == true) {
        statusMessage = '等待录音开始…';
        notifyListeners();
      }
      return;
    }

    // The `files.first` fallback has no trailer, so it needs the same
    // cold-start gate as an unsolicited page: a requested generation was
    // already judged by `_fileListRunMayKick` above.
    if (run == null && !_coldTakePageMayKick(fileId)) {
      stderr.writeln(
        '[MicMode] skip cold-start fallback $fileId: not plausible for this '
        'take',
      );
      return;
    }

    // A page may still name a background/pre-start file after the App take
    // exists (the D3200 can resume that file before its own 1A06). Kicking it
    // would open a fresh background session and supersede the App take's live
    // sink, so only a file this take can own may be started here. A plausible
    // new file still kicks, which keeps the lost-1A06 fallback.
    final take = _appTake;
    if (take != null &&
        !take.appStopRequested &&
        fileId != take.fileId &&
        fileId != take.announcedFileId &&
        _isBackgroundTakeFile(take, fileId)) {
      stderr.writeln(
        '[MicMode] skip live start for background $fileId: App take owns '
        '${take.fileId ?? take.announcedFileId ?? "-"}',
      );
      return;
    }

    // R7: a single 1A/0E page has no generation. Once this take already owns
    // or is starting a file, an older id may never replace it; the current
    // live/queued id is a no-op, and only a newer id may switch (unless it is
    // already a delete candidate/claim). A journal-only equal id stays
    // startable so a paused take can still be resumed.
    final guard = _currentTakeKickGuardId();
    if (guard != null && fileId < guard) {
      stderr.writeln(
        '[MicMode] skip live switch to $fileId: current take guard $guard',
      );
      return;
    }
    if (realtimeState.active &&
        realtimeState.fileId == fileId &&
        (realtimeState.takeToken == _takeToken ||
            (_takeToken == null &&
                _attemptBackgroundSink?.token == realtimeState.takeToken &&
                _attemptBackgroundSink?.fileId == fileId))) {
      return;
    }
    // An equal id already queued or in flight *for this take* is a no-op;
    // queueing it again would re-open (and possibly quarantine) the same sink.
    // A target from a previous take must not swallow this take's request: the
    // device can reuse a file id across takes.
    if (_liveStartRunning != null &&
        ((_liveStartQueuedFileId == fileId &&
                _liveStartQueuedToken == _takeToken) ||
            (_liveStartInFlightFileId == fileId &&
                _liveStartInFlightToken == _takeToken))) {
      return;
    }
    if (guard != null &&
        fileId > guard &&
        (_pendingDeviceDeletes.containsKey(fileId) ||
            _offlineDeleteClaims.containsKey(fileId))) {
      stderr.writeln(
        '[MicMode] skip live switch to $fileId: pending delete/claim',
      );
      return;
    }

    // Fire-and-forget: [_requestLiveStart] contains every failure and keeps a
    // single runner, so a burst of 1A/06/list updates cannot interleave two
    // starts (or two `1A/11` takeovers) on the wire.
    _requestLiveStart(fileId);
    statusMessage = '正在接收录音…';
    notifyListeners();
  }

  /// Requests a live transfer for [fileId]; latest request wins.
  ///
  /// Only one start may own the wire at a time ([_liveStartRunning]). A newer
  /// request replaces any queued one, and the runner picks it up after the
  /// current attempt settles. `stopRecord` and a disconnect bump
  /// [_liveStartGeneration] and clear the queued id, so a superseded start can
  /// never open a session afterwards.
  void _requestLiveStart(int fileId) {
    // The cold-start inventory arm has done its job (or is no longer safe)
    // once any file is requested. The live-evidence latch is deliberately not
    // set here: a request is transport intent, not proof that this take has
    // received audio. An autoRealtime page can kick while the sink is still at
    // zero slices, and a stale `02` from the previous take must not be
    // confirmed on that basis; only a byte increase attributed to this take by
    // `_onRealtimeState` writes the latch.
    _deviceColdKickArm = null;
    _liveStartQueuedFileId = fileId;
    _liveStartQueuedToken = _takeToken;
    if (_liveStartRunning != null) return;
    final run = _drainLiveStarts();
    _liveStartRunning = run;
    unawaited(run);
  }

  Future<void> _drainLiveStarts() async {
    try {
      while (true) {
        final fileId = _liveStartQueuedFileId;
        final queuedToken = _liveStartQueuedToken;
        if (fileId == null) break;
        _liveStartQueuedFileId = null;
        _liveStartQueuedToken = null;
        if (!connected || !_ble.isConnected) break;
        // From here until the attempt settles, the queued id is gone. Record
        // the target (and the take that requested it) so the kick guard and
        // the duplicate check still see this in-flight start.
        // The identity is the token captured when the request was made; a
        // take that replaced it while this attempt waited must not supply the
        // session token written by the 1A/07 (N2). No fallback to the current
        // `_takeToken`: that is exactly the cross-token leak.
        final attemptToken = queuedToken;
        _liveStartInFlightFileId = fileId;
        _liveStartInFlightToken = attemptToken;
        try {
          await _startCurrentRecordingTransfer(
            fileId,
            attemptToken: attemptToken,
          );
        } catch (error) {
          // Every failure is contained here: call sites are fire-and-forget
          // and must not surface an unhandled async error.
          debugPrint('[Realtime] start $fileId failed: $error');
        } finally {
          // Only clear the pair this attempt recorded: a newer target that
          // replaced it must keep its own in-flight evidence.
          if (_liveStartInFlightFileId == fileId &&
              _liveStartInFlightToken == attemptToken) {
            _liveStartInFlightFileId = null;
            _liveStartInFlightToken = null;
          }
        }
      }
    } finally {
      _liveStartRunning = null;
      // A failed/tombstoned attempt must never keep the guard alive after the
      // runner settled: the next file still has to be able to self-rescue.
      // Clear before re-requesting, which starts a new in-flight attempt.
      _liveStartInFlightFileId = null;
      _liveStartInFlightToken = null;
      // A request that arrived while the loop was between its last read and
      // this finally must not be lost.
      final queued = _liveStartQueuedFileId;
      if (queued != null && connected && _ble.isConnected) {
        _requestLiveStart(queued);
      }
    }
  }

  /// Chooses how the next live start for [fileId] opens its local export.
  ///
  /// Append is only returned when the same take can be proven: the stream's
  /// live sink still carries this token, a device identity already recorded a
  /// live edge and the device still reports this exact file, a proved journal
  /// identity is backed by a current-file report plus a non-backwards
  /// duration, or (for App takes) the user explicitly resumed this exact
  /// take/file. A background/pre-start file, a missing token, a reused id or
  /// any unprovable boundary opens fresh (the old bytes are quarantined), and
  /// an unprovable App token is retired first.
  ({RealtimeStartMode mode, int? takeToken, bool identityUnproven})
  _liveStartIdentity(int fileId, {required int? attemptToken}) {
    // The take token is fixed when the attempt is requested. Stream/journal
    // evidence is still read as late as possible, but the identity written to
    // the 1A/07/session belongs to this attempt, never to a take that replaced
    // it while the start waited (N2).
    final token = attemptToken;
    final hint = _resumeHint;
    final explicitResume =
        hint != null && hint.fileId == fileId && hint.takeToken == token;
    if (hint != null && hint.fileId == fileId && hint.takeToken == token) {
      // One-shot: the hint is consumed only by the attempt it was issued for.
      // A stale attempt must not eat the new take's hint (N2). It is only one
      // piece of evidence for the policy below; it never bypasses the
      // current-file/duration gates.
      _resumeHint = null;
    }
    // Scope the App take to this attempt: a take minted/swapped while the
    // start was queued must not supply this attempt's identity.
    final currentAppTake = _appTake;
    final take = currentAppTake != null && currentAppTake.token == token
        ? currentAppTake
        : null;
    if (take != null && _isBackgroundTakeFile(take, fileId)) {
      // The device resumed an older/backlog file. It is not this App take's
      // file; a fresh open keeps its bytes in quarantine and starts a new
      // local export under a background identity.
      final backgroundToken = _mintBackgroundTokenForAttempt(fileId);
      stderr.writeln(
        '[MicMode] background file $fileId opens fresh '
        '(background token $backgroundToken)',
      );
      return (
        mode: RealtimeStartMode.fresh,
        takeToken: backgroundToken,
        identityUnproven: true,
      );
    }

    final currentRestored = _restoredTake;
    final restored = currentRestored != null && currentRestored.token == token
        ? currentRestored
        : null;
    // Caller selection is scoped to the attempt take: the file-id disjuncts
    // used to re-attribute a stale attempt to a newer take (N2).
    final int? callerToken = take != null ? take.token : token;
    final TakeOwner callerOwner = take != null
        ? TakeOwner.app
        : token == null
            ? TakeOwner.background
            : _ownerForToken(token);
    if (callerToken == null) {
      // No identity at all (device-key/foreign take, or a token cleared by a
      // reconnect). Never echo the stream's token — that was the cold-resume
      // `null == null` append bug. Fail closed under a background token.
      final backgroundToken = _mintBackgroundTokenForAttempt(fileId);
      final unproven =
          _realtime.hasTakeTokenForFile(fileId) ||
          _takeIdentity.identityForFile(fileId) != null;
      stderr.writeln(
        '[MicMode] no take identity for $fileId; fresh '
        '(background token $backgroundToken, unproven=$unproven)',
      );
      return (
        mode: RealtimeStartMode.fresh,
        takeToken: backgroundToken,
        identityUnproven: unproven,
      );
    }

    final identity =
        _takeIdentity.identityForFile(fileId) ??
        ((restored != null && restored.fileId == fileId) ? restored : null);
    final streamToken = _realtime.takeTokenForFile(fileId);
    // "The stream still writes this file under *this* token" is the only
    // in-process proof that a paused take never finalized. `hasTakeTokenForFile`
    // cannot serve: it stays true after a finalize.
    final streamLive =
        _realtime.isFileLive(fileId) && streamToken == callerToken;
    // Only an observation for *this* file in the current take generation is
    // evidence. A cache from another id, an earlier take, or a list that
    // predates this take's binding could otherwise veto/confirm the wrong take.
    final currentDuration = _advisoryDurationFor(fileId);
    final plan = _takeIdentityPolicy.decideTakeOpen(
      TakeOpenFacts(
        fileId: fileId,
        callerToken: callerToken,
        callerOwner: callerOwner,
        identity: identity,
        deviceSerial: _currentDeviceId,
        transportDurationMs: currentDuration == null || currentDuration <= 0
            ? null
            : currentDuration,
        deviceReportsSameFile: _deviceReportsFile(fileId),
        fileWasPreExisting:
            (take != null && take.preStartIds.contains(fileId)) ||
            (identity != null && identity.preStartIds.contains(fileId)) ||
            _takeIdentity.wasPreStartId(fileId),
        terminal: take?.appStopRequested == true,
        streamHasToken: _realtime.hasTakeTokenForFile(fileId),
        streamToken: streamToken,
        streamLive: streamLive,
        explicitResume: explicitResume,
      ),
    );
    if (plan.mode == TakeOpenMode.fresh &&
        plan.identityUnproven &&
        plan.token != null &&
        plan.token! > 0 &&
        // Retire only the token that is still current. An orphan attempt
        // (attempt take already gone) must still retire its own journal row
        // below, so this must not additionally require a non-null take.
        plan.token == _takeToken) {
      // The start cannot prove it continues this App take. Never let the old
      // App token flow into a fresh session: retire it (so the journal cannot
      // offer it again on a later cold start) and open under a background
      // token. Nothing here can create delete ownership.
      final retiredFileId = identity?.fileId ?? fileId;
      final retiredStartedAt = identity?.startedAt ?? restored?.startedAt;
      if (take != null) {
        _dropAppTake(
          reason: 'fresh ${plan.reason}; identity unproven',
          phase: TakePhase.superseded,
          fileId: retiredFileId,
        );
      } else {
        _journalTake(
          token: plan.token!,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: retiredStartedAt,
          fileId: retiredFileId,
          preStartIds: identity?.preStartIds ?? const <int>{},
        );
        if (_takeToken == plan.token) {
          _rememberRetiredPreStartIds(
            plan.token,
            startedAt: retiredStartedAt,
          );
          _takeToken = null;
          // The retired App token ended any previous attempt's background
          // sink; the mint below records this attempt's own sink.
          _clearAttemptBackgroundSink();
        }
      }
      // A newer take's restored identity must survive a stale attempt.
      if (currentRestored != null && currentRestored.token == token) {
        _restoredTake = null;
      }
      _resumeHint = null;
      // Mint first, then record: the helper sets this attempt's background
      // sink only after `_mintDeviceToken` cleared the previous one.
      final backgroundToken = _mintBackgroundTokenForAttempt(fileId);
      stderr.writeln(
        '[MicMode] fresh $fileId (${plan.reason}); retired unproven App '
        'identity -> background token $backgroundToken',
      );
      return (
        mode: RealtimeStartMode.fresh,
        takeToken: backgroundToken,
        identityUnproven: true,
      );
    }
    if (plan.mode == TakeOpenMode.resume && plan.token != null) {
      if (!_realtime.hasTakeTokenForFile(fileId)) {
        // Cold resume: seed the journal identity so `_openSession` can prove
        // the append instead of quarantining the old export.
        _realtime.seedTakeTokenForFile(fileId, plan.token);
      } else if (streamToken != plan.token) {
        return (
          mode: RealtimeStartMode.fresh,
          takeToken: plan.token,
          identityUnproven: plan.identityUnproven,
        );
      }
      stderr.writeln(
        '[MicMode] resume $fileId token=${plan.token} (${plan.reason})',
      );
      return (
        mode: RealtimeStartMode.resume,
        takeToken: plan.token,
        identityUnproven: plan.identityUnproven,
      );
    }
    final freshToken =
        plan.token ?? _mintBackgroundTokenForAttempt(fileId);
    stderr.writeln(
      '[MicMode] fresh $fileId token=$freshToken (${plan.reason})',
    );
    return (
      mode: RealtimeStartMode.fresh,
      takeToken: freshToken,
      identityUnproven: plan.identityUnproven,
    );
  }

  Future<void> _startCurrentRecordingTransfer(
    int fileId, {
    required int? attemptToken,
  }) async {
    _bindCurrentRecording(fileId: fileId);
    final generation = _liveStartGeneration;

    // Set once [RealtimeBleStream.beginTransportTakeover] has armed a head
    // barrier. It is handed to `startForFileWithMode` (which consumes it) or
    // released in the `finally` below on every abort path, so a failed attempt
    // can never leave a barrier behind for an unrelated start.
    int? takeoverToken;

    try {
      await _yieldAutoTransfer();
      if (!connected || !_ble.isConnected) return;
      if (!recording && info?.recording != true) return;
      if (generation != _liveStartGeneration) return;

      // A pull may own the transport, or may be about to claim it. Cancel and
      // await it *before* deciding the takeover path: a manual pull blocked in
      // `_exportDir`/part-open has not reached `onTransportStart` yet, so the
      // sticky flag alone cannot see it. Bumping the generation first makes
      // the pull's pre-write check and its queued `1A/07` guard false, so the
      // released pull can never write its start after the live one.
      final pullGeneration = ++_pullTransportGeneration;
      final pullWasInFlight = _pullInFlight != null;
      _blePull.cancel();
      final abandonedPull = _pullInFlight;
      if (abandonedPull != null) {
        try {
          await abandonedPull.timeout(
            const Duration(seconds: 2),
            onTimeout: () {},
          );
        } catch (_) {}
      }
      if (!connected || !_ble.isConnected) return;
      if (!recording && info?.recording != true) return;
      if (generation != _liveStartGeneration) return;

      // Sticky is set only after the pull actually put its `1A/07` on the
      // wire; a pull that was still preparing never did, so there is nothing
      // to stop. But it *was* in flight when this live start was requested and
      // its tail could already be on the way: take the conservative takeover
      // path (stop+drain, head barrier, suspect finalize) for it too.
      final takeover = _pullTransportMayBeLive || pullWasInFlight;

      if (takeover) {
        // Arm the barrier before the stop: from this point a `1A/06` is
        // ignored and no slice is buffered, and the barrier is bound to the
        // start that will consume this token.
        final token = _realtime.beginTransportTakeover();
        takeoverToken = token;
        try {
          // Stop the abandoned transport before a live one starts; the drain
          // window lets the device's queued tail arrive with no live sink open.
          // The generation guard tombstone-cancels a `1A/11` that was overtaken
          // by stop/disconnect while it waited behind another write.
          await _writeWire(
            DeviceCommands.stopBtTransport(),
            wireClass: WireClass.transport,
            stillValid: () => generation == _liveStartGeneration,
          );
        } catch (error) {
          // A cancelled/failed stop must *not* fall through to `startForFile`:
          // opening a live session on top of the old transport would append the
          // device's stale tail to the new file. Keep the sticky flag so the
          // next attempt retries the takeover.
          debugPrint('[Realtime] stopBtTransport failed: $error');
          return;
        }
        if (generation != _liveStartGeneration) return;
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!connected || !_ble.isConnected) return;
        if (!recording && info?.recording != true) return;
        if (generation != _liveStartGeneration) return;
        // The stop and its drain are complete, so the slice-drop scope can end.
        // The head barrier stays bound to `token` until the start consumes it.
        _realtime.endTransportTakeover(token);
        if (pullGeneration == _pullTransportGeneration) {
          // The abandoned transport is stopped and drained; a later live take
          // must not repeat the takeover for it.
          _pullTransportMayBeLive = false;
        }
      }

      if (generation != _liveStartGeneration) return;
      // Never open a live session without the file-key session: without it the
      // ciphertext slices are decoded as Opus and become loud noise.
      if (!encryptReady) {
        final ok = await establishEncryptSession();
        if (!ok) {
          statusMessage = '录音暂时无法解密，请重新连接设备后重试';
          errorMessage = '设备未就绪，无法接收实时录音';
          notifyListeners();
          return;
        }
        if (generation != _liveStartGeneration) return;
        if (!connected || !_ble.isConnected) return;
        if (!recording && info?.recording != true) return;
      }
      try {
        // Hand ownership of the token to the stream. From here on the stream
        // either consumes it (matching `1A/07` head becomes mandatory) or
        // keeps it in its pending-start slot; it must not be cancelled here.
        // The identity is decided as late as possible for the stream/hint
        // evidence, but the take token is the one this attempt captured when
        // it was requested (N2): a newer take must not be written into this
        // attempt's 1A/07/session.
        final identity = _liveStartIdentity(
          fileId,
          attemptToken: attemptToken,
        );
        // Reusing a file id must never rename/quarantine a file the player
        // still holds: stop playback before the fresh open touches the path.
        if (identity.mode == RealtimeStartMode.fresh &&
            (playingFileId == fileId ||
                (playingPath != null &&
                    ExportCatalog.fileIdFromPath(playingPath!) == fileId))) {
          await stopPlayback();
        }
        final token = takeoverToken;
        takeoverToken = null;
        await _realtime.startForFileWithMode(
          fileId,
          mode: identity.mode,
          takeToken: identity.takeToken,
          takeoverToken: token,
          identityUnproven: identity.identityUnproven,
        );
      } catch (error) {
        // The stream reports `start_failed`; the controller seam only needs to
        // avoid an unhandled async error from its unawaited call sites.
        debugPrint('[Realtime] start $fileId failed: $error');
      }
    } finally {
      final pending = takeoverToken;
      if (pending != null) _realtime.cancelTransportTakeover(pending);
    }
  }

  Future<void> _yieldAutoTransfer() async {
    final done = _autoTransferDone;
    if (done == null) return;
    _autoTransferYieldRequested = true;
    // Invalidate the pull's transport generation *before* cancelling: a `1A/07`
    // that is still queued must be tombstoned by the arbiter rather than
    // written after the caller takes the transport. This is what keeps the
    // 2 s wait from having to cover a queued frame.
    _pullTransportGeneration++;
    _blePull.cancel();
    // Wait for the old sink and packet subscription to close before another
    // caller takes ownership of the shared BLE puller.
    await done.future;
  }

  // ── Device file list: single-flight generations ──────────────────────
  //
  // Only one 1B/0E inventory request may be in flight. Pages are matched to
  // the generation that requested them; a page whose generation is gone is
  // dropped instead of overwriting a newer list. Manual-delete confirmation
  // uses a non-publishing run, so it can never make a file disappear from the
  // UI before the device has confirmed the deletion.
  _FileListRun? _activeFileListRun;
  int _fileListGeneration = 0;
  Future<void> _fileListStartGate = Future<void>.value();
  Timer? _fileListPageTimeout;
  Timer? _fileListRunTimeout;
  Duration? _fileListLastActivityElapsed;

  /// Most recent complete inventory generation that can prove a manifest.
  ///
  /// The pre-start delete drain uses it to require `startedAtElapsed` after the
  /// candidate's `done`, on the same recorder and link. `1A/0E` single pages and
  /// direct `files` assignments never update it: they carry no request time, so
  /// they cannot prove the device listed the file after the take ended.
  _FreshInventory? _lastFreshInventory;

  /// Read-only test probe for the most recent fresh-inventory evidence.
  ///
  /// Never used by a production gate; tests assert that a generation with a
  /// page-fit-rejected row is not published as delete evidence.
  @visibleForTesting
  ({List<int> fileIds, bool suspect, Duration startedAtElapsed})?
  get debugLastFreshInventory {
    final evidence = _lastFreshInventory;
    if (evidence == null) return null;
    return (
      fileIds: evidence.snapshot.files.map((file) => file.fileId).toList(),
      suspect: evidence.snapshot.suspect,
      startedAtElapsed: evidence.snapshot.startedAtElapsed,
    );
  }

  bool get _loadingFileListPages =>
      _activeFileListRun != null && !_activeFileListRun!.done;

  Future<void> refreshLocalFiles() async {
    if (_liveProcessing || isExporting || needsWifiJoin || _wavCleanupRunning) {
      return;
    }
    final loaded = await _loadLocalExports();
    // Count only this pull's failure: a background load must not make the
    // user's refresh look failed (and a cleanup takeover returns true).
    if (!loaded) localLibraryRefreshFailureSeq++;
  }

  /// Pull-to-refresh remains active until the device inventory has arrived.
  Future<void> refreshDeviceFiles() async {
    if (!connected ||
        isExporting ||
        needsWifiJoin ||
        downloadingFileId != null ||
        // The batch reserves the link before `phase` turns busy; a list
        // request must not interleave with its serial pulls.
        _bleBatchDownloadRunning ||
        phase == AppPhase.busy ||
        phase == AppPhase.connecting) {
      return;
    }
    // Coalesce: a second pull while the first list is still streaming joins
    // that generation instead of sending another request. The future resolves
    // only when the run finishes (final page, 8 s page timeout or 20 s run
    // timeout), matching the old `_fileRefreshDone` contract.
    await _startFileListRun('refresh', coalesce: true);
  }

  /// Starts (or joins) a list generation and waits until its first write has
  /// been issued. Used by call sites that only need the request on the wire.
  Future<void> _requestFileList(
    String origin, {
    required bool coalesce,
    Duration? after,
    bool bypassBusyGuard = false,
  }) async {
    final run = await _beginFileListRun(
      origin,
      coalesce: coalesce,
      after: after,
      bypassBusyGuard: bypassBusyGuard,
    );
    if (run == null) return;
    await run.firstWrite;
  }

  /// Starts (or joins) a list generation and returns its completed snapshot.
  Future<_FileListSnapshot> _startFileListRun(
    String origin, {
    required bool coalesce,
    Duration? after,
    bool bypassBusyGuard = false,
  }) async {
    final run = await _beginFileListRun(
      origin,
      coalesce: coalesce,
      after: after,
      bypassBusyGuard: bypassBusyGuard,
    );
    if (run == null) {
      deviceLibraryLoaded = true;
      deviceLibraryLoadFailed = false;
      notifyListeners();
      return _FileListSnapshot(
        result: _FileListResult.skipped,
        files: List<OfflineFileEntry>.from(files),
        generation: _fileListGeneration,
        startedAtElapsed: _deleteClock.elapsed,
        suspect: true,
      );
    }
    return run.completer.future;
  }

  Future<_FileListRun?> _beginFileListRun(
    String origin, {
    required bool coalesce,
    Duration? after,
    bool bypassBusyGuard = false,
  }) async {
    if (!connected || !_ble.isConnected) return null;
    if (!bypassBusyGuard) {
      if (isExporting ||
          needsWifiJoin ||
          downloadingFileId != null ||
          _bleBatchDownloadRunning ||
          phase == AppPhase.connecting) {
        return null;
      }
    }
    // Capture the request's own boundary before any await. A non-coalescing
    // request may wait for the previous generation and a quiet window; stamping
    // the run only afterwards would let a status0 request issued before a new
    // take look like a page requested after it.
    final requestedAtElapsed = _deleteClock.elapsed;
    final requestedToken = _takeToken;
    final requestedTransportEpoch = _transportReportEpoch;
    final requestedConnectionEpoch = _connectionEpoch;
    final requestedDeviceId = _currentDeviceId;
    // Serialise generation starts: two non-coalescing callers must each get
    // their own generation, not race into one or create two active runs.
    final previousStart = _fileListStartGate;
    final gate = Completer<void>();
    _fileListStartGate = gate.future;
    try {
      await previousStart;
      if (coalesce) {
        final active = _activeFileListRun;
        if (active != null && !active.done) return active;
      } else {
        // Freshness hard rule: wait for an in-flight generation to end, then
        // leave a quiet window so its late pages cannot be mistaken for ours.
        final active = _activeFileListRun;
        if (active != null && !active.done) {
          await active.completer.future;
          if (!connected || !_ble.isConnected) return null;
        }
        await _waitFileListQuietWindow(after);
      }
      if (!connected || !_ble.isConnected) return null;
      final run = _FileListRun(
        generation: ++_fileListGeneration,
        origin: origin,
        startedAtElapsed: _deleteClock.elapsed,
        requestedAtElapsed: requestedAtElapsed,
        publish: !origin.startsWith('deleteConfirm'),
        deviceId: requestedDeviceId,
        connectionEpoch: requestedConnectionEpoch,
        transportEpoch: requestedTransportEpoch,
        requestedToken: requestedToken,
      );
      _activeFileListRun = run;
      if (run.publish) {
        // Keep the old rows visible while the page is in flight; the UI only
        // consumes these flags when `files` is empty.
        deviceLibraryLoaded = false;
        deviceLibraryLoadFailed = false;
      }
      _fileListRunTimeout = Timer(fileListRunTimeout, () {
        if (!identical(_activeFileListRun, run) || run.done) return;
        _finishFileListRun(run, _FileListResult.timeout, suspect: true);
      });
      run.firstWrite = _writeFirstFileListPage(run);
      return run;
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  }

  Future<void> _waitFileListQuietWindow(Duration? boundary) async {
    // Both the caller's boundary (e.g. the delete write completing) and the
    // last observed page/run activity must be quiet: a previous generation can
    // still be draining a late page after the write finished, and using only
    // the boundary would let that page seed the confirmation run.
    var base = boundary;
    final lastActivity = _fileListLastActivityElapsed;
    if (lastActivity != null && (base == null || lastActivity > base)) {
      base = lastActivity;
    }
    if (base == null) return;
    final remaining = fileListQuietWindow - (_deleteClock.elapsed - base);
    if (remaining > Duration.zero) {
      await Future<void>.delayed(remaining);
    }
  }

  Future<void> _writeFirstFileListPage(_FileListRun run) async {
    void markOnWire() => run.firstWriteDone = true;
    try {
      if (run.publish) {
        final sent = await _sendChecked(
          DeviceCommands.listFilesWithEndTime(page: 0),
          label: '正在获取录音列表…',
          onWireCompleted: markOnWire,
        );
        if (!sent) {
          // The request never reached the wire. This is a failed load, not a
          // successful "device has no recordings" answer.
          _finishFileListRun(run, _FileListResult.writeFailed, suspect: true);
        }
      } else {
        // Confirmation runs must not touch phase/status/error: S7 owns the
        // success message and the failure text is set by the delete flow.
        // They still use the serial wire so the page cannot overtake a
        // queued delete/list command.
        await _writeWire(
          DeviceCommands.listFilesWithEndTime(page: 0),
          onWireCompleted: markOnWire,
        );
      }
    } catch (error) {
      debugPrint('[Files] list request failed: $error');
      if (run.publish) {
        errorMessage = '无法获取录音列表，请重试';
      }
      _finishFileListRun(run, _FileListResult.writeFailed, suspect: true);
    } finally {
      // `onWireCompleted` already flipped this at the platform write's
      // completion, before the run's own future could resume; a page handled
      // after that boundary is this generation's response. This is only the
      // failure/fallback path (`_writeWire` threw before the job completed).
      run.firstWriteDone = true;
    }
  }

  /// Forgets cancellation suppressions for ids the device no longer lists.
  ///
  /// Only a complete, non-suspect, non-empty inventory is evidence that an id
  /// is gone: a generation-less `1A/0E` page may be one page of a larger list,
  /// and an empty page proves nothing. A plain refresh that still contains the
  /// id must not resurrect background retry: that would make the user's cancel
  /// meaningless.
  void _pruneUserCancelledExportIds() {
    if (_userCancelledExportIds.isEmpty) return;
    final present = files.map((file) => file.fileId).toSet();
    _userCancelledExportIds.removeWhere((id) => !present.contains(id));
  }

  void _finishFileListRun(
    _FileListRun? run,
    _FileListResult result, {
    bool suspect = false,
  }) {
    if (run != null) {
      if (run.done) return;
      run.done = true;
      if (identical(_activeFileListRun, run)) _activeFileListRun = null;
    } else if (_activeFileListRun != null) {
      return;
    }
    _fileListPageTimeout?.cancel();
    _fileListPageTimeout = null;
    _fileListRunTimeout?.cancel();
    _fileListRunTimeout = null;
    _fileListLastActivityElapsed = _deleteClock.elapsed;
    if (run != null) {
      // A page rejected by `_pageFitsCurrentTake` already marked the run
      // suspect. That fact is sticky: its rows are still merged into the
      // snapshot, so a later complete page must not publish them as fresh
      // inventory/delete evidence.
      run.suspect =
          run.suspect || suspect || result != _FileListResult.complete;
      final snapshot = _FileListSnapshot(
        result: result,
        files: _sortFilesNewestFirst(run.pages.values),
        generation: run.generation,
        startedAtElapsed: run.startedAtElapsed,
        suspect: run.suspect,
      );
      if (run.publish) {
        // Every terminal result ends the loading state. Only results that mean
        // "we could not get a trustworthy list" are failures; a disconnect or
        // an explicit skip is not an empty inventory.
        deviceLibraryLoaded = true;
        deviceLibraryLoadFailed =
            result == _FileListResult.timeout ||
            result == _FileListResult.rejected ||
            result == _FileListResult.incomplete ||
            result == _FileListResult.writeFailed;
        if (result == _FileListResult.complete) {
          files = _sortFilesNewestFirst(run.pages.values);
          // Only a complete, non-suspect, non-empty inventory may retire a
          // cancellation suppression; an empty page is not evidence that the
          // device dropped the id.
          if (!run.suspect && files.isNotEmpty) _pruneUserCancelledExportIds();
          statusMessage = '${files.length} 条录音';
          final lastList = run.lastList;
          if (lastList != null) {
            _kickRealtimeFromFileList(lastList, run: run);
            _scheduleAutoTransferMissing();
          }
        } else if (result == _FileListResult.timeout) {
          errorMessage = '刷新超时，请下拉重试';
        } else if (result == _FileListResult.incomplete) {
          errorMessage ??= '无法获取全部录音，请刷新重试';
        } else if (result == _FileListResult.writeFailed) {
          errorMessage ??= '无法获取录音列表，请重试';
        }
      }
      // Only a complete, non-suspect generation may later supply a manifest to
      // the pre-start drain. It is stamped with the recorder/link it was issued
      // on; the drain re-checks both plus `startedAtElapsed`.
      if (result == _FileListResult.complete && !run.suspect) {
        _lastFreshInventory = _FreshInventory(
          snapshot: snapshot,
          deviceId: run.deviceId,
          connectionEpoch: run.connectionEpoch,
        );
      }
      // A completed inventory can supply the manifest a held auto-delete
      // candidate was waiting for. Confirmation generations must not re-arm
      // themselves (that would bypass their own retry ladder).
      if (result == _FileListResult.complete &&
          !run.origin.startsWith('deleteConfirm')) {
        _reschedulePendingDeviceDeletes();
      }
      // A finalize-tail claim cannot pull while an inventory generation owns
      // the wire; once it settles, retry (the generation may also have just
      // supplied the manifest the claim needs). A failed pull is not
      // re-scheduled here, so this cannot spin on a file the device cannot
      // deliver.
      if (_offlineDeleteClaims.isNotEmpty &&
          !run.origin.startsWith('deleteConfirm')) {
        _scheduleAutoTransferMissing();
      }
      if (!run.completer.isCompleted) {
        run.completer.complete(snapshot);
      }
    }
    notifyListeners();
  }

  Future<void> listFiles() async {
    final run = await _beginFileListRun('listFiles', coalesce: true);
    if (run == null) return;
    // Preserve the old contract: callers only wait for the request write.
    await run.firstWrite;
  }

  void _handleFileListPage(OfflineFileList list) {
    final run = _activeFileListRun;
    if (run == null || run.done) {
      // A late page from a previous generation: never let it rewrite `files`.
      return;
    }
    // Evidence/inventory pages are accepted only after this generation's
    // request write completed. A page that arrives while the write is still in
    // flight may be the previous generation's tail: treating it as evidence
    // would let a pre-delete inventory confirm a deletion, and a truncated
    // page could overwrite `files`.
    if (!run.firstWriteDone) {
      return;
    }
    _fileListPageTimeout?.cancel();
    _fileListPageTimeout = null;
    final fits = _pageFitsCurrentTake(run, list);
    if (fits) {
      run.lastList = list;
      run.currentTransportTimestamp = list.currentTransportTimestamp;
      final currentTransport = list.currentTransportTimestamp;
      if (currentTransport != null && currentTransport > 0) {
        _recordTransportObservation(
          fileId: currentTransport,
          duration: list.currentTransportDuration,
          // Request generation gates the page; its execution time is the
          // binding boundary. An autoRealtime request issued at app_start may
          // be created before the live edge but its page arrives after it.
          startedAtElapsed: run.startedAtElapsed,
          transportEpoch: run.transportEpoch,
          connectionEpoch: run.connectionEpoch,
          deviceId: run.deviceId,
        );
      }
    } else {
      // Keep the inventory rows (the Files tab may still show them), but the
      // page may never become `lastList`, identity evidence or a kick. Marking
      // the run suspect also keeps it out of `_lastFreshInventory`.
      run.suspect = true;
      stderr.writeln(
        '[MicMode] stale list page ${run.generation} (${run.origin}): '
        'requested token ${run.requestedToken ?? "-"} / current '
        '${_takeToken ?? "-"}, live ${realtimeState.fileId ?? "-"}',
      );
    }
    for (final file in list.files) {
      run.pages[file.fileId] = file;
    }
    _fileListLastActivityElapsed = _deleteClock.elapsed;
    if (run.publish) {
      files = _sortFilesNewestFirst(run.pages.values);
    }

    if (list.fileCount == 10) {
      run.page++;
      final requestedPage = run.page;
      if (run.publish) {
        statusMessage = '正在获取录音列表…（${files.length} 条）';
        notifyListeners();
      }
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 50), () async {
          if (!identical(_activeFileListRun, run) || run.done) return;
          if (!connected || !_ble.isConnected) return;
          try {
            await _writeWire(
              DeviceCommands.listFilesWithEndTime(page: run.page),
            );
            // The device may silently never answer this page (BLE hiccup,
            // busy firmware) — without a timeout the run would stay active
            // forever and this partial list would never finalize.
            _fileListPageTimeout = Timer(fileListPageTimeout, () {
              if (!identical(_activeFileListRun, run) ||
                  run.done ||
                  run.page != requestedPage) {
                return;
              }
              if (run.publish) {
                statusMessage =
                    '${files.length} 条录音（第 ${requestedPage + 1} 页无响应）';
              }
              _finishFileListRun(
                run,
                _FileListResult.incomplete,
                suspect: true,
              );
            });
          } catch (error) {
            debugPrint('[Files] list page request failed: $error');
            if (run.publish) {
              errorMessage = '无法获取全部录音，请刷新重试';
            }
            _finishFileListRun(run, _FileListResult.incomplete, suspect: true);
          }
        }),
      );
      return;
    }

    _finishFileListRun(run, _FileListResult.complete);
  }

  /// Auto-refresh offline file inventory when the Files tab is shown.
  /// Skips if disconnected, mid-export, or already busy on the wire.
  Future<void> refreshFilesOnTabEnter() async {
    if (!connected) return;
    if (isExporting || needsWifiJoin) return;
    if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
    await listFiles();
  }

  void _scheduleAutoTransferMissing() {
    // A paused take is still open on the device: its local mirror must not be
    // touched by a background pull. Resume/stop reschedules on their own. The
    // same applies while a dropped App take may still be open.
    if (_disposed ||
        _autoTransferRunning ||
        recordingPaused ||
        deviceTakeMayBeOpen) {
      return;
    }
    // "Delete when done" must still finish with automatic transfer off. The
    // one pull allowed in that state is the exact file a finalize-tail claim
    // is waiting for; with no claim this is a no-op, so no unrelated file is
    // ever downloaded behind the user's back.
    if (!autoRealtime && _offlineDeleteClaims.isEmpty) return;
    final forAutoDelete = !autoRealtime;
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 200),
        () => _autoTransferMissingFiles(forAutoDelete: forAutoDelete),
      ),
    );
  }

  /// The offline pull's transport-claim bookkeeping.
  ///
  /// The pull's `1A/07` is submitted through [BleFilePull.writeGuarded] with a
  /// generation guard, and [onTransportStart] fires immediately before that
  /// frame is handed to the arbiter — the first moment the pull can possibly
  /// leave a device-side transport behind. A frame tombstoned later (generation
  /// changed while queued) keeps the sticky flag set: the takeover path still
  /// writes `1A/11` + drain, which is harmless and conservative.
  Future<String> _pullDeviceFile(
    OfflineFileEntry file, {
    required void Function(int received, int expected) onProgress,
    bool Function()? stillValid,
  }) {
    final generation = ++_pullTransportGeneration;
    final future = _blePull.pullFile(
      file,
      onProgress: onProgress,
      onTransportStart: () {
        if (generation == _pullTransportGeneration) {
          _pullTransportMayBeLive = true;
        }
      },
      // A pull is only valid while it still owns the transport *and* the link
      // exists. The connection listener also cancels it, but keeping the
      // link state here makes the pull fail closed even if that event is late
      // or missed: `BleFilePull` re-checks this while waiting for slices, so
      // a disconnect ends the pull immediately instead of after its 90 s
      // inactivity timeout.
      stillValid: () =>
          generation == _pullTransportGeneration &&
          connected &&
          _ble.isConnected &&
          (stillValid?.call() ?? true),
    );
    final tracked = future.then<void>(
      (_) {
        if (generation == _pullTransportGeneration) {
          _pullTransportMayBeLive = false;
        }
      },
      onError: (Object _) {
        // Cancelled/failed: the 1A/07 may already be on the wire, so the next
        // live start must still stop the abandoned transport.
      },
    );
    _pullInFlight = tracked;
    tracked.whenComplete(() {
      if (identical(_pullInFlight, tracked)) _pullInFlight = null;
    });
    return future;
  }

  /// Catch up completed recordings over BLE without interrupting the current
  /// recording/realtime stream. Device and local lists remain newest-first.
  ///
  /// [forAutoDelete] marks the one pass allowed while [autoRealtime] is off:
  /// it may only pull files a pending finalize-tail delete claim still owns.
  /// Other unexported device files are left untouched for the user.
  Future<void> _autoTransferMissingFiles({bool forAutoDelete = false}) async {
    if (_disposed || _autoTransferRunning) return;
    if (_wavCleanupRunning) return;
    if (!autoRealtime && !forAutoDelete) return;
    if (_loadingFileListPages || downloadingFileId != null) return;
    if (!connected || !_ble.isConnected || files.isEmpty) return;
    if (_bleBatchDownloadRunning) return;
    if (recording ||
        recordingPaused ||
        info?.recording == true ||
        realtimeState.active) {
      return;
    }
    if (isWifiExportSession || isExporting) return;
    if (phase == AppPhase.connecting || phase == AppPhase.busy) return;

    _autoTransferRunning = true;
    final done = _autoTransferDone = Completer<void>();
    _autoTransferYieldRequested = false;
    notifyListeners();
    var exported = 0;
    final failed = <int>[];
    // Filled as transfers finish so the delete-claim check in `finally` only
    // trusts files this pass actually produced a locally readable copy for
    // (a pull that failed or a file that vanished is never in here).
    final completeIds = <int>{};
    // A finalize-tail claim created while this pass is already running cannot
    // be in the `missing` snapshot below. Remember the ids that were already
    // present so `finally` can ask for exactly one extra pass for the new one.
    final claimsAtStart = _offlineDeleteClaims.keys.toSet();
    try {
      await _loadLocalExports(notify: false);
      completeIds.addAll(await _completeLocalExportIds(files));
      // A local `.opus` longer than the pinned manifest is corruption, not a
      // finalize tail. Drop that delete intent before any transfer: a normal
      // pass may still re-download the file as an ordinary missing export, but
      // the repaired copy must never turn the old claim into a delete.
      _dropCorruptOfflineDeleteClaims();
      final List<OfflineFileEntry> missing;
      if (forAutoDelete) {
        missing = _offlineDeleteClaimTargets(completeIds);
      } else {
        missing = ExportCatalog.unexportedNewestFirst(files, completeIds)
          // A manifest with no payload bytes cannot be verified after the pull
          // and would be re-downloaded forever; leave it to an explicit refresh.
          ..removeWhere((file) => file.payloadBytes <= 0)
          // A cancelled user download must not be re-pulled by the background
          // pass. This is intentionally only the normal (non-claim) branch:
          // a finalize-tail claim's exact copy is never suppressed here.
          ..removeWhere(
            (file) => _userCancelledExportIds.contains(file.fileId),
          );
      }
      if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) return;
      if (missing.isEmpty) {
        // A claim-only pass has nothing to say to the user when the device
        // inventory has not (re)listed its file yet; keep the status quiet.
        if (!forAutoDelete) statusMessage = '已导出录音已是最新';
        return;
      }

      if (!encryptReady) await establishEncryptSession();
      if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) return;
      phase = AppPhase.busy;

      for (final file in missing) {
        if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) break;
        _autoDownloadingFileId = file.fileId;
        _bleDownloadProgress = BleDownloadProgress(
          fileId: file.fileId,
          received: 0,
          expected: file.payloadBytes,
        );
        String progressMessage([String progress = '']) {
          final deviceIds = files.map((file) => file.fileId).toSet();
          final completed = deviceIds.intersection(completeIds).length;
          return '自动传输 $completed/${deviceIds.length}$progress · ${file.title}';
        }

        var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
        try {
          statusMessage = progressMessage();
          notifyListeners();
          final rawPath = await _pullDeviceFile(
            file,
            onProgress: (received, expected) {
              if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) {
                return;
              }
              final now = DateTime.now();
              if (now.difference(lastProgressAt) <
                  const Duration(milliseconds: 250)) {
                return;
              }
              lastProgressAt = now;
              _bleDownloadProgress = BleDownloadProgress(
                fileId: file.fileId,
                received: received,
                expected: expected,
              );
              statusMessage = progressMessage(
                _downloadProgressSuffix(received, expected),
              );
              notifyListeners();
            },
          );
          final path = await _autoConvertExportToWav(rawPath, register: false);
          // A "downloaded" entry must point at a real local copy. A pull that
          // finished after its target was removed (or a conversion that
          // produced nothing) must stay missing and be retried, never be
          // registered as complete.
          if (!await _isUsableLocalExport(path)) {
            failed.add(file.fileId);
            logs = [
              'AUTO EXPORT ${file.fileId} missing after conversion: $path',
              ...logs,
            ].take(80).toList();
            continue;
          }
          _registerExportedPaths([path]);
          _forgetFailedBackgroundWavConversion(file.fileId);
          completeIds.add(file.fileId);
          exported++;
          if (!_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) {
            statusMessage = progressMessage();
          }
          notifyListeners();
        } on BleFilePullCancelled {
          break;
        } catch (error) {
          failed.add(file.fileId);
          logs = [
            'AUTO EXPORT ${file.fileId} failed: $error',
            ...logs,
          ].take(80).toList();
          if (!connected || !_ble.isConnected) break;
        }
      }

      if (failed.isNotEmpty) {
        errorMessage = '有 ${failed.length} 条录音自动传输失败，刷新后将重试';
      }
      if (!_autoTransferYieldRequested) {
        statusMessage = exported > 0
            ? '已自动传输 $exported 条录音'
            : failed.isEmpty
            ? statusMessage
            : '自动传输未完成';
      }
    } finally {
      _autoDownloadingFileId = null;
      _bleDownloadProgress = null;
      _autoTransferRunning = false;
      _autoTransferDone = null;
      // Read before `_completeOfflineDeleteClaims`: a successful completion may
      // consume the claim, but the cancelled pass still owes one retry if the
      // claim survived (e.g. it was never pulled at all).
      final restartForClaims = _autoTransferRestartForClaims;
      _autoTransferRestartForClaims = false;
      // Only after the transfer pass is over may a finalize-tail claim become
      // a delete candidate; the pull owns the BLE transport until here.
      await _completeOfflineDeleteClaims(completeIds);
      // A claim that appeared during this pass was not in its `missing`
      // snapshot. Run one more pass now that the transport is free; a claim
      // that survives a failed pull is not re-scheduled here, so this cannot
      // loop on a file the device cannot deliver. `restartForClaims` is the
      // exception: it is requested once by `setAutoRealtime(false)` when a
      // normal pass was cancelled, and is consumed by this `finally`.
      if (!_disposed &&
          (restartForClaims ||
              _offlineDeleteClaims.keys.any(
                (id) => !claimsAtStart.contains(id),
              ))) {
        _scheduleAutoTransferMissing();
      }
      // Never clear a user command's or a delete's busy phase: whichever owner
      // finishes first must leave the other owner's busy intact.
      _releaseBusyIfIdle();
      done.complete();
      notifyListeners();
    }
  }

  /// ` 45% · 1.2 MB / 2.7 MB`, or ` · 已收 1.2 MB（大小未知）`.
  ///
  /// Appended to the existing download status line; the percentage keeps the
  /// historical wording while the byte pair makes an unknown/advancing total
  /// explainable.
  String _downloadProgressSuffix(int received, int expected) {
    if (expected > 0) {
      final percent = (received * 100 / expected).clamp(0, 100).floor();
      return ' $percent% · ${StorageSummary.formatBytes(received)} / '
          '${StorageSummary.formatBytes(expected)}';
    }
    return ' · 已收 ${StorageSummary.formatBytes(received)}（大小未知）';
  }

  /// Whether this pass must stop touching the BLE transport.
  ///
  /// [forAutoDelete] is true only for the claim-only pass that may run with
  /// automatic transfer off, so `!autoRealtime` is not a yield reason there.
  bool _shouldYieldAutoTransfer({bool forAutoDelete = false}) =>
      _disposed ||
      _autoTransferYieldRequested ||
      (!autoRealtime && !forAutoDelete) ||
      (forAutoDelete && !autoDeleteDeviceRecordings) ||
      !connected ||
      !_ble.isConnected ||
      downloadingFileId != null ||
      recording ||
      recordingPaused ||
      deviceTakeMayBeOpen ||
      info?.recording == true ||
      realtimeState.active;

  /// Drops claims whose local `.opus` already grew past the pinned manifest.
  ///
  /// Such a copy is corruption, not a finalize tail. The claim-only path
  /// refuses to pull it; a normal auto-transfer pass may still replace it with
  /// the exact device file as an ordinary missing export, but this method
  /// removes the delete intent first so the repaired copy cannot be deleted
  /// under the stale claim.
  void _dropCorruptOfflineDeleteClaims() {
    if (_offlineDeleteClaims.isEmpty) return;
    for (final claim in _offlineDeleteClaims.values.toList()) {
      final id = claim.fileId;
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      var opusLength = -1;
      try {
        final file = File(claim.opusPath);
        if (file.existsSync()) opusLength = file.lengthSync();
      } catch (_) {}
      if (opusLength <= claim.manifestBytes) continue;
      _offlineDeleteClaims.remove(id);
      _recordDeviceDeleteStatus(
        fileId: id,
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.localIncomplete,
        localCopyConfirmed: false,
        deviceId: claim.deviceId,
      );
      stderr.writeln(
        '[MicMode] keep device file $id: local copy longer than manifest '
        '($opusLength > ${claim.manifestBytes}); drop claim',
      );
    }
  }

  /// Device entries a pending finalize-tail claim may still pull.
  ///
  /// Used only for the claim-only pass (automatic transfer off). The list is
  /// restricted to ids that still have a claim whose manifest bytes did not
  /// change since final: a changed file may contain a later device-key take,
  /// so it must never be downloaded (nor deleted) under the old claim. Such a
  /// claim is dropped with the same rule `_completeOfflineDeleteClaims` uses.
  /// An id already backed by a complete local export needs no pull; the
  /// `finally` of the pass turns it into a delete candidate.
  List<OfflineFileEntry> _offlineDeleteClaimTargets(Set<int> completeIds) {
    final targets = <OfflineFileEntry>[];
    for (final claim in _offlineDeleteClaims.values.toList()) {
      final id = claim.fileId;
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      // A claim is bound to the recorder that produced it. Another device can
      // report the same (second-resolution) fileId and byte count; pulling it
      // here would overwrite the App take's local copy and then delete an
      // unrelated recording. Drop the intent instead of following it.
      if (claim.deviceId != _currentDeviceId) {
        _offlineDeleteClaims.remove(id);
        stderr.writeln(
          '[MicMode] keep device file $id: claim belongs to another device '
          '(${claim.deviceId ?? "-"})',
        );
        continue;
      }
      OfflineFileEntry? entry;
      for (final file in files) {
        if (file.fileId == id) {
          entry = file;
          break;
        }
      }
      // The inventory has not (re)listed this id yet. Keep the claim and wait
      // for the next completed list; pulling without a fresh manifest cannot
      // prove the local copy byte-exact.
      if (entry == null) continue;
      final manifestBytes = entry.payloadBytes;
      if (manifestBytes <= 0) continue;
      if (manifestBytes != claim.manifestBytes) {
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.manifestStale,
          localCopyConfirmed: true,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: manifest changed after final '
          '(${claim.manifestBytes} -> $manifestBytes)',
        );
        continue;
      }
      var opusLength = -1;
      try {
        final file = File(claim.opusPath);
        if (file.existsSync()) opusLength = file.lengthSync();
      } catch (_) {}
      if (opusLength > manifestBytes) {
        // A local mirror longer than the manifest is corruption, not a
        // finalize tail; the post-pull verification would refuse it anyway.
        // This path never "repairs" it into a deletion, and a normal transfer
        // drops the claim before re-downloading the file as a missing export.
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: local copy longer than manifest '
          '($opusLength > $manifestBytes)',
        );
        continue;
      }
      if (completeIds.contains(id)) continue;
      targets.add(entry);
    }
    return targets;
  }

  /// Turns a finalize-tail claim into a delete candidate once the background
  /// transfer produced a byte-exact local `.opus`.
  ///
  /// Only called from `_autoTransferMissingFiles`'s `finally`, after the pull
  /// has released the BLE transport. `completeIds` contains the files that
  /// this pass finished with a locally readable export (pull plus WAV
  /// conversion or its playable `.opus` fallback), so a failed or vanished
  /// pull can never be mistaken for a complete local copy. An incomplete
  /// claim stays for a later pass; a claim whose local copy grew past the
  /// manifest — or whose exact copy vanished outright — can never become true
  /// and is dropped to keep the device file.
  Future<void> _completeOfflineDeleteClaims(Set<int> completeIds) async {
    if (_offlineDeleteClaims.isEmpty) return;
    if (_disposed || _autoTransferYieldRequested) return;
    if (!autoDeleteDeviceRecordings) {
      _offlineDeleteClaims.clear();
      return;
    }
    for (final claim in _offlineDeleteClaims.values.toList()) {
      final id = claim.fileId;
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      if (claim.deviceId != _currentDeviceId) {
        // The same fileId/byte count on another recorder is a different take.
        // Never turn this claim into a delete candidate there.
        _offlineDeleteClaims.remove(id);
        stderr.writeln(
          '[MicMode] keep device file $id: claim belongs to another device '
          '(${claim.deviceId ?? "-"})',
        );
        continue;
      }
      if (!completeIds.contains(id)) continue;
      OfflineFileEntry? entry;
      for (final file in files) {
        if (file.fileId == id) {
          entry = file;
          break;
        }
      }
      if (entry == null) continue;
      final manifestBytes = entry.payloadBytes;
      if (manifestBytes <= 0) continue;
      if (manifestBytes != claim.manifestBytes) {
        // The file changed after the App stop (for example a later device-key
        // take resumed it). The pull would fetch someone else's audio too, so
        // this claim can never justify deleting the file.
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.manifestStale,
          localCopyConfirmed: true,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: manifest changed after final '
          '(${claim.manifestBytes} -> $manifestBytes)',
        );
        continue;
      }
      var opusExists = false;
      var opusLength = -1;
      try {
        final file = File(claim.opusPath);
        opusExists = file.existsSync();
        if (opusExists) opusLength = file.lengthSync();
      } catch (_) {}
      if (!opusExists) {
        // The claim's exact local copy is gone (deleted locally, quarantined
        // by a same-id reuse, or consumed by a conversion that registered a
        // different path). The claim can never prove byte-exactness again,
        // and left parked it would re-arm claim-only pulls forever. Retire
        // the intent — the device file stays and whatever local copy this
        // pass produced is untouched (fail closed).
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: local copy missing after '
          'completion; retire claim',
        );
        continue;
      }
      if (opusLength > manifestBytes) {
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: local copy longer than manifest '
          '($opusLength > $manifestBytes)',
        );
        continue;
      }
      if (opusLength != manifestBytes) continue;
      // `completeIds` says this pass registered a usable export; re-check the
      // exact completeness the delete policy relies on rather than trusting a
      // stale path left over from the realtime mirror.
      //
      // The catalogue exposes one path per id and prefers `.wav`, so a derived
      // WAV whose finalize tail lost a frame used to hide a byte-exact
      // `<id>.opus` forever (and re-armed the pull on every pass). Resolve
      // every candidate the claim/catalogue can name and accept the first
      // exact one. Deletion additionally requires a byte-exact `.opus` and the
      // claim's own path: a WAV duration is not payload evidence, and the
      // journal gate compares `identity.exactPath` with the candidate path.
      final resolved = await _resolveCompleteOfflineCopy(
        entry,
        claim: claim,
        requireExactOpus: true,
      );
      if (resolved == null) continue;
      if (!p.equals(p.absolute(resolved), p.absolute(claim.exactPath))) {
        // A different local file proved the bytes, but the delete candidate
        // (and the journal) is bound to `exactPath`. Never retarget it to a
        // path the take did not produce; retire the claim and keep the device
        // file, which is the fail-closed outcome.
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: exact copy '
          '${p.basename(resolved)} is not the claimed path; retire claim',
        );
        continue;
      }
      var resolvedLength = -1;
      try {
        resolvedLength = File(resolved).lengthSync();
      } catch (_) {}
      if (resolvedLength != manifestBytes) continue;
      // The length is byte-exact, but an equal-length corrupted copy (for
      // example ciphertext decoded as Opus) would still authorize `1A/10`.
      // Probe a bounded sample (first/middle/last frame) and fail closed: the
      // claim stays so a repaired or re-pulled file is retried once its
      // length/mtime key changes.
      final verdict = await _probeOpusSamples(resolved, fileId: id);
      if (verdict != OpusSampleVerdict.ok) {
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: opus sample probe '
          '${verdict.name}',
        );
        continue;
      }
      if (_disposed) return;
      if (!autoDeleteDeviceRecordings) {
        _offlineDeleteClaims.clear();
        break;
      }
      if (claim.deviceId != _currentDeviceId) {
        _offlineDeleteClaims.remove(id);
        stderr.writeln(
          '[MicMode] keep device file $id: device changed during completion',
        );
        continue;
      }
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      _offlineDeleteClaims.remove(id);
      stderr.writeln(
        '[MicMode] offline completion verified $id '
        '($resolvedLength bytes); queue delete',
      );
      // The claim carries the original take token and exact path; never
      // substitute the *current* `_takeToken` (a later take with the same id
      // would inherit the delete intent).
      final take =
          _AppTake(
              startedAt: _now(),
              preStartIds: const <int>{},
              token: claim.takeToken,
            )
            ..fileId = id
            ..appStopRequested = true;
      _queueDeviceDeleteCandidate(
        fileId: id,
        opusPath: claim.exactPath,
        bytesReceived: resolvedLength,
        sequenceGaps: 0,
        resumedSession: false,
        integritySuspect: false,
        identityUnproven: false,
        appTake: take,
      );
    }
  }

  /// On-demand single-file download over BLE — no Wi‑Fi SoftAP setup needed.
  /// Wi‑Fi export is only worth the join dance for multiple files at once.
  ///
  /// The batch entry point below shares [_downloadFileOverBleCore]; these
  /// guards and messages are deliberately kept identical to the pre-batch
  /// behaviour (including a manual pull taking priority over auto transfer).
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    if (_liveProcessing ||
        _isRecordingAudioLocked(file.fileId, localPathFor(file.fileId))) {
      errorMessage = '录音保存后再下载';
      notifyListeners();
      return;
    }
    // A dropped App take may still be open on the device; downloading could
    // read the live file and its id cannot be matched to the unknown take.
    if (deviceTakeMayBeOpen) {
      errorMessage = '录音状态待确认，请先结束录音';
      notifyListeners();
      return;
    }
    if (!connected || !_ble.isConnected) {
      errorMessage = '请先通过 BLE 连接';
      notifyListeners();
      return;
    }
    if (!canDownloadOverBle) {
      errorMessage = '当前传输结束后再下载';
      notifyListeners();
      return;
    }

    _manualPullActive = true;
    _manualPullCancelRequested = false;
    // An explicit download is the user's retry: the id becomes eligible for
    // the background pass again, and a previous cancellation no longer
    // suppresses it.
    _userCancelledExportIds.remove(file.fileId);
    var cancelled = false;
    try {
      cancelled =
          await _downloadFileOverBleCore(file) == _BleDownloadResult.cancelled;
    } finally {
      _manualPullActive = false;
      _manualPullCancelRequested = false;
      _bleDownloadProgress = null;
      downloadingFileId = null;
      _releaseBusyIfIdle();
      notifyListeners();
      // A cancelled pull must not schedule a background re-pull: 200 ms later
      // `_autoDownloadingFileId` would make the freshly cancelled file
      // undeletable again. Non-cancelled completion keeps the old retry.
      if (!cancelled) _scheduleAutoTransferMissing();
    }
  }

  /// Download [fileIds] one at a time over BLE.
  ///
  /// Deliberately serial: the device transport carries one pull at a time. The
  /// whole batch is refused up front when any entry point that owns the
  /// transport or a live take is active, so no item can slip past a guard
  /// between the UI check and the first `1A/07`. Each item then reuses the
  /// single-file core, so conversion/registration stay one code path.
  ///
  /// [cancelBleBatchDownload] stops between items; the in-flight pull is not
  /// interrupted. Failed and never-started ids are returned in input order as
  /// `remainingIds` and are the only ids a retry should resubmit.
  Future<BatchDownloadOutcome> downloadFilesOverBle(
    Iterable<int> fileIds,
  ) async {
    final requested = <int>[];
    for (final id in fileIds) {
      if (!requested.contains(id)) requested.add(id);
    }
    // An explicit batch (including a retry of failed items) re-enables those
    // ids for the background pass. This happens only after the disposed and
    // blocked gates below: a refused batch never reaches the wire, so it must
    // not retire the user's cancellation either (the next background pass
    // would then re-pull the id and make it undeletable again).
    // `_pruneUserCancelledExportIds` stays the only automatic retirement path.
    if (requested.isEmpty) {
      return const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [],
        remainingIds: [],
        cancelled: false,
      );
    }
    if (_disposed) {
      return BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: const [],
        remainingIds: List<int>.of(requested),
        cancelled: false,
      );
    }

    final blocked = _bleBatchDownloadBlockedReason(requested);
    if (blocked != null) {
      errorMessage = blocked;
      notifyListeners();
      return BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [for (final id in requested) (fileId: id, reason: blocked)],
        remainingIds: List<int>.of(requested),
        cancelled: false,
      );
    }

    // The batch will run: only now retire these ids' cancellations. A refused
    // call above never reaches the wire and therefore never re-enables an id
    // the user explicitly cancelled.
    for (final id in requested) {
      _userCancelledExportIds.remove(id);
    }

    // Synchronous before the first await: a second call while this batch is
    // preparing must be rejected by [_bleBatchDownloadBlockedReason].
    _bleBatchDownloadRunning = true;
    _bleBatchCancelRequested = false;
    _batchProgress = null;
    // The batch owns the link from here on, but the preparation below
    // (`_loadLocalExports` plus the per-file stat loop) happens before the
    // first `1A/07`. Publish busy synchronously so the UI closes delete /
    // Wi-Fi export / refresh for that window instead of only from the first
    // item's notification on.
    phase = AppPhase.busy;
    statusMessage = '正在准备批量下载…';
    errorMessage = null;
    notifyListeners();
    var downloaded = 0;
    var skipped = 0;
    var cancelled = false;
    final failedReasons = <int, String>{};
    final remainingSet = <int>{};

    try {
      // The in-memory catalog can be stale (a file removed in Finder keeps its
      // mapping). Refresh it like the auto transfer does, then use the exact
      // single-row completeness rule — not "mapping exists".
      await _loadLocalExports(notify: false);

      final entriesById = {for (final file in files) file.fileId: file};
      final attempts = <OfflineFileEntry>[];
      for (final id in requested) {
        final entry = entriesById[id];
        if (entry == null) {
          failedReasons[id] = '录音不存在，请刷新后重试';
          remainingSet.add(id);
        } else {
          attempts.add(entry);
        }
      }

      final complete = await _completeLocalExportIds(attempts);
      final pending = <OfflineFileEntry>[];
      for (final entry in attempts) {
        if (complete.contains(entry.fileId)) {
          skipped++;
        } else {
          pending.add(entry);
        }
      }
      // A stop tapped while preparing must not be swallowed when every item
      // already has a complete local copy: the loop body never runs, but the
      // user's request still has to be reported as a cancellation.
      if (pending.isEmpty && _bleBatchCancelRequested) cancelled = true;

      batchLoop:
      for (var i = 0; i < pending.length; i++) {
        if (_disposed) {
          remainingSet.addAll(pending.skip(i).map((file) => file.fileId));
          break;
        }
        if (_bleBatchCancelRequested) {
          cancelled = true;
          remainingSet.addAll(pending.skip(i).map((file) => file.fileId));
          break;
        }
        final file = pending[i];
        _batchProgress = BatchProgress(
          kind: BatchProgressKind.bleDownload,
          index: i + 1,
          total: pending.length,
          label: file.title,
          canCancel: true,
        );
        statusMessage = '正在下载 ${i + 1}/${pending.length}… ${file.title}';
        errorMessage = null;
        notifyListeners();

        // Yield before every item so a stop tap / connection-state listener
        // runs before the next `1A/07`, not after it.
        await Future<void>.delayed(Duration.zero);
        if (_bleBatchCancelRequested) {
          cancelled = true;
          remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
          break;
        }
        final stop = _bleBatchStopReason();
        if (stop != null) {
          failedReasons[file.fileId] = stop;
          remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
          errorMessage = stop == '连接中断' ? '连接中断，批量下载已停止' : '录音正在使用，批量下载已停止';
          break;
        }

        final result = await _downloadFileOverBleCore(file);
        if (_disposed) {
          remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
          break;
        }
        switch (result) {
          case _BleDownloadResult.downloaded:
            downloaded++;
          case _BleDownloadResult.skipped:
            skipped++;
          case _BleDownloadResult.disconnected:
            failedReasons[file.fileId] = '连接中断';
            remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
            errorMessage = '连接中断，批量下载已停止';
            break batchLoop;
          case _BleDownloadResult.recordingInUse:
            failedReasons[file.fileId] = '录音正在使用';
            remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
            errorMessage = '录音正在使用，批量下载已停止';
            break batchLoop;
          case _BleDownloadResult.cancelled:
            // The user cancelled the in-flight item: stop the whole batch and
            // report it as cancellation. It is not a failed item, so it must
            // not contribute a "下载已取消" failure to the outcome.
            if (_bleBatchCancelRequested) {
              cancelled = true;
              remainingSet.add(file.fileId);
              remainingSet.addAll(
                pending.skip(i + 1).map((entry) => entry.fileId),
              );
              break batchLoop;
            }
            // A live takeover cancels the pull. If that is why, report the
            // live-take reason and stop instead of starting another pull.
            final stop = _bleBatchStopReason();
            failedReasons[file.fileId] = stop ?? '下载已取消';
            remainingSet.add(file.fileId);
            if (stop != null) {
              remainingSet.addAll(
                pending.skip(i + 1).map((entry) => entry.fileId),
              );
              errorMessage = stop == '连接中断' ? '连接中断，批量下载已停止' : '录音正在使用，批量下载已停止';
              break batchLoop;
            }
          case _BleDownloadResult.failed:
            final stop = _bleBatchStopReason();
            failedReasons[file.fileId] = stop ?? '下载失败';
            remainingSet.add(file.fileId);
            if (stop != null) {
              remainingSet.addAll(
                pending.skip(i + 1).map((entry) => entry.fileId),
              );
              errorMessage = stop == '连接中断' ? '连接中断，批量下载已停止' : '录音正在使用，批量下载已停止';
              break batchLoop;
            }
        }
      }
      // A stop tapped during the last item (pull, conversion or skipped path)
      // is only visible here: the loop's next-iteration check never runs and
      // `finally` clears the flag before the outcome is reported. Only the two
      // user-facing cancel APIs set this flag — the disconnect and live-take
      // paths never do — so reporting a cancellation here cannot rewrite a
      // genuine failure: failed/disconnected items are still kept in
      // `failedReasons` and `remainingSet`.
      if (_bleBatchCancelRequested) cancelled = true;
    } finally {
      _batchProgress = null;
      _bleDownloadProgress = null;
      _bleBatchCancelRequested = false;
      _bleBatchDownloadRunning = false;
      downloadingFileId = null;
      if (cancelled) {
        statusMessage = '已停止批量下载';
        errorMessage = null;
      } else if (remainingSet.isNotEmpty) {
        statusMessage = '已下载 $downloaded 个录音，${remainingSet.length} 个未完成';
        errorMessage ??= '有 ${remainingSet.length} 个录音未下载完成';
      } else if (downloaded > 0) {
        statusMessage = '已下载 $downloaded 个录音';
      } else if (skipped > 0) {
        statusMessage = '所选录音均已有本地副本';
      }
      _releaseBusyIfIdle();
      if (!_disposed) notifyListeners();
      // Same rule as the single-file entry: a cancelled batch must not start
      // a background re-pull that would re-lock the delete gate.
      if (!cancelled) _scheduleAutoTransferMissing();
    }

    return BatchDownloadOutcome(
      downloaded: downloaded,
      skipped: skipped,
      failed: [
        for (final id in requested)
          if (failedReasons.containsKey(id))
            (fileId: id, reason: failedReasons[id]!),
      ],
      remainingIds: [
        for (final id in requested)
          if (remainingSet.contains(id)) id,
      ],
      cancelled: cancelled,
    );
  }

  /// Ask the running BLE batch to stop after the current item completes.
  ///
  /// The in-flight pull is never interrupted: a truncated transport would be
  /// worse than finishing one item. The loop checks this before each item.
  void cancelBleBatchDownload() {
    if (!_bleBatchDownloadRunning || _bleBatchCancelRequested) return;
    _bleBatchCancelRequested = true;
    notifyListeners();
  }

  /// Interrupt the manual/batch pull that currently owns the BLE transport.
  ///
  /// Unlike [cancelBleBatchDownload] (stop between items), this abandons the
  /// in-flight pull: the pull throws its cancellation, the item is reported as
  /// cancelled (not failed), and the status returns to a deletable ready
  /// state. A request made before the pull's `1A/07` is kept in
  /// [_manualPullCancelRequested] because `BleFilePull.pullFile` resets its own
  /// `_cancelled` flag at entry; the generation bump closes the same window
  /// through the pull's `stillValid` predicate.
  void cancelBleDownload() {
    if (_bleBatchDownloadRunning) {
      final id = downloadingFileId;
      if (id != null) _userCancelledExportIds.add(id);
      _bleBatchCancelRequested = true;
      _pullTransportGeneration++;
      _blePull.cancel();
      notifyListeners();
      return;
    }
    if (!_manualPullActive) return;
    final id = downloadingFileId;
    if (id != null) _userCancelledExportIds.add(id);
    _manualPullCancelRequested = true;
    _pullTransportGeneration++;
    _blePull.cancel();
    notifyListeners();
  }

  /// Shared, fail-closed guard for the whole batch.
  ///
  /// This intentionally duplicates the single-file checks instead of calling
  /// [downloadFileOverBle] once per id: the UI's `busy` is not a security
  /// boundary, and a batch must refuse before any pull (not midway).
  String? _bleBatchDownloadBlockedReason(List<int> ids) {
    if (_bleBatchDownloadRunning) return '当前传输结束后再下载';
    if (_wavCleanupRunning) return '正在清理 WAV，请稍后重试';
    if (_liveProcessing ||
        realtimeState.active ||
        _liveStartRunning != null ||
        _finalizingRecordings.isNotEmpty ||
        ids.any((id) => _isRecordingAudioLocked(id, localPathFor(id)))) {
      return '录音保存后再下载';
    }
    if (deviceTakeMayBeOpen) return '录音状态待确认，请先结束录音';
    if (!connected || !_ble.isConnected) return '请先通过 BLE 连接';
    if (autoTransferActive ||
        activeBleDownloadFileId != null ||
        deletingDeviceFileIds.isNotEmpty ||
        !canDownloadOverBle) {
      return '当前传输结束后再下载';
    }
    return null;
  }

  /// Why the batch must not start its next item, if anything.
  ///
  /// [canDownloadOverBle] cannot be used here: it is false while this batch
  /// owns the pull by design.
  String? _bleBatchStopReason() {
    if (!connected || !_ble.isConnected) return '连接中断';
    if (_liveProcessing ||
        realtimeState.active ||
        _liveStartRunning != null ||
        _finalizingRecordings.isNotEmpty ||
        deviceTakeMayBeOpen) {
      return '录音正在使用';
    }
    return null;
  }

  /// The single-item pull + convert + register body.
  ///
  /// Guards are the caller's job (the public single-file entry point and the
  /// batch loop both run them). Global cleanup (`downloadingFileId`, busy
  /// release, auto-transfer scheduling) stays with the caller so a batch does
  /// not release the transport or schedule a background pass between items.
  Future<_BleDownloadResult> _downloadFileOverBleCore(
    OfflineFileEntry file,
  ) async {
    if (_disposed) return _BleDownloadResult.cancelled;
    downloadingFileId = file.fileId;
    phase = AppPhase.busy;
    errorMessage = null;
    statusMessage = '正在下载 ${file.title}…';
    _bleDownloadProgress = BleDownloadProgress(
      fileId: file.fileId,
      received: 0,
      expected: file.payloadBytes,
    );
    notifyListeners();
    var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      await _yieldAutoTransfer();
      if (_disposed) return _BleDownloadResult.cancelled;
      // The auto transfer may have finished this file while yielding.
      if ((await _completeLocalExportIds([file])).contains(file.fileId)) {
        statusMessage = '已下载 ${file.title}';
        return _BleDownloadResult.skipped;
      }
      if (_manualPullCancelRequested || _bleBatchCancelRequested) {
        statusMessage = '已取消下载';
        return _BleDownloadResult.cancelled;
      }
      if (!encryptReady) await establishEncryptSession();
      if (!connected || !_ble.isConnected) {
        return _BleDownloadResult.disconnected;
      }
      if (_liveProcessing) return _BleDownloadResult.recordingInUse;
      // A live start owns the transport from the moment it is requested (it
      // has not published `realtimeState.active` until its `1A/07` completes).
      // Starting a manual pull in that window would put the pull's `1A/07`
      // right behind the live one and let its tail pollute the live export.
      if (realtimeState.active || _liveStartRunning != null) {
        statusMessage = '录音保存后再下载';
        return _BleDownloadResult.recordingInUse;
      }
      // Last cancellation checkpoint: `BleFilePull.pullFile` resets its own
      // `_cancelled` at entry, so a cancel that arrived during the yield or
      // the encrypt handshake would otherwise be lost.
      if (_manualPullCancelRequested || _bleBatchCancelRequested) {
        statusMessage = '已取消下载';
        return _BleDownloadResult.cancelled;
      }

      phase = AppPhase.busy;
      notifyListeners();
      final rawPath = await _pullDeviceFile(
        file,
        // `cancelBleBatchDownload` stops between items: the in-flight pull
        // (already on the wire, `1A/07` sent) must finish and be converted,
        // otherwise stopping would truncate the current item's `.part`.
        // Manual `cancelBleDownload` still aborts the pull immediately through
        // `_manualPullCancelRequested`.
        stillValid: () => !_manualPullCancelRequested,
        onProgress: (received, expected) {
          final now = DateTime.now();
          if (now.difference(lastProgressAt) <
              const Duration(milliseconds: 250)) {
            return;
          }
          lastProgressAt = now;
          _bleDownloadProgress = BleDownloadProgress(
            fileId: file.fileId,
            received: received,
            expected: expected,
          );
          statusMessage =
              '正在下载${_downloadProgressSuffix(received, expected)} '
              '· ${file.title}';
          notifyListeners();
        },
      );
      final path = await _autoConvertExportToWav(rawPath, register: false);
      // Same rule as the auto transfer: "已下载" must point at a real local
      // copy. A target removed while the pull was still writing stays missing.
      if (!await _isUsableLocalExport(path)) {
        logs = [
          'DOWNLOAD ${file.fileId} missing after conversion: $path',
          ...logs,
        ].take(80).toList();
        errorMessage = '下载失败，请重新连接设备后重试';
        statusMessage = '下载失败';
        return _BleDownloadResult.failed;
      }
      _registerExportedPaths([path]);
      _forgetFailedBackgroundWavConversion(file.fileId);
      statusMessage = '已下载 ${file.title}';
      return _BleDownloadResult.downloaded;
    } on BleFilePullCancelled {
      statusMessage = '已取消下载';
      return _BleDownloadResult.cancelled;
    } catch (e) {
      errorMessage = '下载失败，请重新连接设备后重试';
      statusMessage = '下载失败';
      return _BleDownloadResult.failed;
    }
  }

  Future<Set<int>> _completeLocalExportIds(
    Iterable<OfflineFileEntry> deviceFiles,
  ) async {
    final complete = <int>{};
    // `deviceFiles` is normally the controller's live `files` list, and the
    // awaits below let a delete or a new list page remove entries in place
    // (`files.removeWhere`). Iterating the live list threw
    // ConcurrentModificationError mid-pass; snapshot it so the pass answers
    // for the inventory it started with.
    for (final file in deviceFiles.toList()) {
      // Any exact candidate counts: a bad derived WAV (a finalize tail frame
      // that libopus could not decode) must not hide a byte-exact `.opus` of
      // the same id from the completion set.
      if (await _resolveCompleteOfflineCopy(file) != null) {
        complete.add(file.fileId);
      }
    }
    return complete;
  }

  /// Disk facts for one local export path.
  ///
  /// Only facts are cached — never a completeness verdict. Every answer is
  /// recomputed from these facts plus the *current* device manifest, so a list
  /// refresh cannot be hidden by a stale boolean.
  ///
  /// [mtimeMs] is part of the cache key: an append (the realtime mirror writes
  /// one 160 B frame at a time), a truncation, a rewrite or a `.part` rename
  /// changes it and forces a re-stat. [wavDurationMs] is the only fact whose
  /// content is not fully described by length+mtime, so it expires after
  /// [_localWavHeaderTtl]; delete-confirmation paths additionally re-read it
  /// through [hasLocalExportCopyFresh].
  _LocalFileFacts? _localFileFactsFor(String path, {bool fresh = false}) {
    _localFileFactsProbeCount++;
    final normalized = p.normalize(p.absolute(path));
    final base = p.basename(normalized);
    if (fresh) {
      _localFileStatCount++;
      try {
        final stat = File(path).statSync();
        if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
          _localFileFacts.remove(path);
          return null;
        }
        final facts = _buildLocalFileFacts(
          path,
          stat.size,
          stat.modified.microsecondsSinceEpoch,
        );
        _localFileFacts[path] = facts;
        return facts;
      } catch (_) {
        _localFileFacts.remove(path);
        return null;
      }
    }
    final dir = p.dirname(normalized);
    final snapshot = _ensureLocalDirSnapshot(dir);
    final entry = snapshot.entries[base];
    if (entry == null || !entry.isFile || entry.length <= 0) {
      _localFileFacts.remove(path);
      return null;
    }
    final cached = _localFileFacts[path];
    if (cached != null &&
        cached.length == entry.length &&
        cached.mtimeUs == entry.mtimeUs) {
      if (base.endsWith('.wav')) {
        if (_now().difference(cached.wavHeaderReadAt) <
            _localWavHeaderTtl) {
          return cached;
        }
      } else {
        return cached;
      }
    }
    final facts = _buildLocalFileFacts(path, entry.length, entry.mtimeUs);
    _localFileFacts[path] = facts;
    return facts;
  }

  _LocalFileFacts _buildLocalFileFacts(String path, int length, int mtimeUs) {
    final name = p.basename(path);
    return _LocalFileFacts(
      length: length,
      mtimeUs: mtimeUs,
      mtimeMs: mtimeUs ~/ 1000,
      wavDurationMs: name.endsWith('.wav')
          ? _readWavDurationMsSync(path, length)
          : null,
      wavHeaderReadAt: _now(),
    );
  }

  _LocalDirSnapshot _ensureLocalDirSnapshot(String normalizedDir) {
    final generation = _localFactsReadGeneration;
    final existing = _localDirSnapshots[normalizedDir];
    if (existing != null &&
        existing.lastDirStatGeneration == generation) {
      return existing;
    }
    var modifiedUs = -1;
    var changedUs = -1;
    var isDirectory = false;
    try {
      _localDirStatCount++;
      final stat = Directory(normalizedDir).statSync();
      if (stat.type == FileSystemEntityType.directory) {
        isDirectory = true;
        modifiedUs = stat.modified.microsecondsSinceEpoch;
        changedUs = stat.changed.microsecondsSinceEpoch;
      }
    } catch (_) {
      // Missing or unreadable directory: an empty snapshot fails closed
      // without falling back to one stat per candidate path.
    }
    if (!isDirectory) {
      final missing = _LocalDirSnapshot(
        modifiedUs: -1,
        changedUs: -1,
        entries: const {},
        lastDirStatGeneration: generation,
      );
      _localDirSnapshots[normalizedDir] = missing;
      return missing;
    }
    if (existing != null &&
        existing.modifiedUs == modifiedUs &&
        existing.changedUs == changedUs) {
      final reused = _LocalDirSnapshot(
        modifiedUs: modifiedUs,
        changedUs: changedUs,
        entries: existing.entries,
        lastDirStatGeneration: generation,
      );
      _localDirSnapshots[normalizedDir] = reused;
      return reused;
    }
    final entries = <String, _LocalDirEntry>{};
    try {
      for (final child in Directory(
        normalizedDir,
      ).listSync(followLinks: false)) {
        final base = p.basename(child.path);
        try {
          _localFileStatCount++;
          final stat = child.statSync();
          entries[base] = _LocalDirEntry(
            isFile: stat.type == FileSystemEntityType.file,
            length: stat.size,
            mtimeUs: stat.modified.microsecondsSinceEpoch,
          );
        } catch (_) {
          // A broken link or unreadable entry is not a valid local copy.
        }
      }
    } catch (_) {}
    final snapshot = _LocalDirSnapshot(
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      entries: entries,
      lastDirStatGeneration: generation,
    );
    _localDirSnapshots[normalizedDir] = snapshot;
    return snapshot;
  }

  _LocalFileFacts? _verifyLocalFileFactsNow(String path) {
    final normalized = p.normalize(p.absolute(path));
    final dir = p.dirname(normalized);
    final base = p.basename(normalized);
    _localFileStatCount++;
    try {
      final stat = File(path).statSync();
      final mtimeUs = stat.modified.microsecondsSinceEpoch;
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
        _localFileFacts.remove(path);
        _updateLocalDirEntry(
          dir,
          base,
          _LocalDirEntry(
            isFile: stat.type == FileSystemEntityType.file,
            length: stat.size,
            mtimeUs: mtimeUs,
          ),
        );
        return null;
      }
      final facts = _buildLocalFileFacts(path, stat.size, mtimeUs);
      _localFileFacts[path] = facts;
      _updateLocalDirEntry(
        dir,
        base,
        _LocalDirEntry(isFile: true, length: stat.size, mtimeUs: mtimeUs),
      );
      return facts;
    } catch (_) {
      _localFileFacts.remove(path);
      _updateLocalDirEntry(dir, base, null);
      return null;
    }
  }

  void _updateLocalDirEntry(
    String normalizedDir,
    String base,
    _LocalDirEntry? entry,
  ) {
    final snapshot = _localDirSnapshots[normalizedDir];
    if (snapshot == null) return;
    final entries = Map<String, _LocalDirEntry>.of(snapshot.entries);
    if (entry == null) {
      entries.remove(base);
    } else {
      entries[base] = entry;
    }
    _localDirSnapshots[normalizedDir] = _LocalDirSnapshot(
      modifiedUs: snapshot.modifiedUs,
      changedUs: snapshot.changedUs,
      entries: entries,
      lastDirStatGeneration: snapshot.lastDirStatGeneration,
    );
  }

  void _installLocalDirectorySnapshot(
    String dirPath,
    Iterable<String> paths,
  ) {
    final normalizedDir = p.normalize(p.absolute(dirPath));
    var modifiedUs = -1;
    var changedUs = -1;
    try {
      _localDirStatCount++;
      final stat = Directory(normalizedDir).statSync();
      if (stat.type == FileSystemEntityType.directory) {
        modifiedUs = stat.modified.microsecondsSinceEpoch;
        changedUs = stat.changed.microsecondsSinceEpoch;
      }
    } catch (_) {}
    final entries = <String, _LocalDirEntry>{};
    for (final path in paths) {
      final normalized = p.normalize(p.absolute(path));
      if (!p.equals(p.dirname(normalized), normalizedDir)) continue;
      try {
        _localFileStatCount++;
        final stat = File(path).statSync();
        entries[p.basename(normalized)] = _LocalDirEntry(
          isFile: stat.type == FileSystemEntityType.file,
          length: stat.size,
          mtimeUs: stat.modified.microsecondsSinceEpoch,
        );
      } catch (_) {}
    }
    _localDirSnapshots[normalizedDir] = _LocalDirSnapshot(
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      entries: entries,
      lastDirStatGeneration: _localFactsReadGeneration,
    );
  }

  void _installMissingLocalDirectorySnapshot(String dirPath) {
    final normalizedDir = p.normalize(p.absolute(dirPath));
    _localDirSnapshots[normalizedDir] = _LocalDirSnapshot(
      modifiedUs: -1,
      changedUs: -1,
      entries: const {},
      lastDirStatGeneration: _localFactsReadGeneration,
    );
  }

  int? _readWavDurationMsSync(String path, int length) {
    RandomAccessFile? input;
    try {
      input = File(path).openSync();
      final header = Uint8List.fromList(
        input.readSync(length < 44 ? length : 44),
      );
      return AudioDuration.wavDurationFromHeader(
        header,
        length,
      )?.inMilliseconds;
    } catch (_) {
      return null;
    } finally {
      try {
        input?.closeSync();
      } catch (_) {}
    }
  }

  /// Runs the bounded Opus probe for one local `.opus`, with a short memory.
  ///
  /// Fail closed: every verdict other than [OpusSampleVerdict.ok] means the
  /// caller must keep the device file / WAV. The memory is keyed by
  /// path+length+mtime and expires, so a rewritten file retries at once and a
  /// still-broken one is not decoded on every pass. An unavailable libopus is
  /// process-wide and only backs off briefly.
  Future<OpusSampleVerdict> _probeOpusSamples(
    String path, {
    int? fileId,
    bool force = false,
  }) async {
    final id = fileId ?? ExportCatalog.fileIdFromPath(path) ?? -1;
    final facts = _localFileFactsFor(path, fresh: true);
    if (facts == null) return OpusSampleVerdict.ioError;
    if (!force) {
      final remembered = _opusSampleMemory.failureFor(
        fileId: id,
        path: path,
        length: facts.length,
        mtimeMs: facts.mtimeMs,
      );
      if (remembered != null) return remembered;
    }
    if (_opusSampleMemory.unavailableBackoffActive) {
      return OpusSampleVerdict.unavailable;
    }
    final probe = opusSampleProbe;
    _opusSampleProbeCount++;
    OpusSampleVerdict verdict;
    try {
      verdict = probe != null
          ? await probe(path)
          : await OpusSampleProbe.check(path);
    } catch (_) {
      verdict = OpusSampleVerdict.ioError;
    }
    if (verdict == OpusSampleVerdict.unavailable) {
      _opusSampleMemory.rememberUnavailable();
    } else {
      _opusSampleMemory.clearUnavailableBackoff();
      if (verdict == OpusSampleVerdict.ok) {
        _opusSampleMemory.forget(
          fileId: id,
          path: path,
          length: facts.length,
          mtimeMs: facts.mtimeMs,
        );
      } else {
        _opusSampleMemory.rememberFailure(
          fileId: id,
          path: path,
          length: facts.length,
          mtimeMs: facts.mtimeMs,
          verdict: verdict,
        );
      }
    }
    return verdict;
  }

  /// The one exactness rule for a local copy of [file].
  ///
  /// Both the synchronous display/confirmation path and the asynchronous
  /// deletion path call this, so they can never disagree. Unknown suffixes and
  /// `.part` files are never a copy (fail closed), and `.opus.bin` stays a raw
  /// undecrypted fallback rather than a playable local recording.
  bool _matchesExactLocalCopy({
    required String name,
    required int length,
    required int? wavDurationMs,
    required OfflineFileEntry file,
  }) {
    // The list size is not a byte count, but `payloadBytes` is: 160 B of
    // payload per reported list unit. A zero-length manifest can never prove
    // a local copy complete.
    if (file.payloadBytes <= 0) return false;
    if (length <= 0) return false;
    if (name.endsWith('.opus.bin')) return false;
    if (name.endsWith('.opus')) {
      // Raw Opus exports are exactly one 160 B frame per 20 ms list unit.
      // A 95 % length is still a truncated recording, so require exact.
      return length == file.payloadBytes;
    }
    if (name.endsWith('.wav')) {
      // A WAV must parse and describe the same audio. An unreadable header
      // (e.g. a 12-byte RIFF/WAVE stub) is incomplete, and one millisecond
      // covers the container rounding.
      return wavDurationMs != null &&
          (wavDurationMs - file.durationMs).abs() <= 1;
    }
    return false;
  }

  /// First local path that is an exact copy of [entry], or null.
  ///
  /// Candidate order is fixed: the claim's take-bound exact path, its mirror
  /// path, the canonical `<id>.opus` beside either, then the catalogue's
  /// preferred path and the canonical `<id>.opus` beside it. The catalogue
  /// exposes only one path per id (`ExportCatalog.newestPathsFirst` prefers
  /// `.wav`), so the canonical `.opus` fallback is what lets a byte-exact copy
  /// survive a bad derived WAV.
  ///
  /// Every candidate is bound to [entry.fileId] through
  /// [ExportCatalog.fileIdFromPath]; a path that names another recording is
  /// never accepted. Claim paths are only considered when the claim still
  /// belongs to this device and pins the manifest being judged.
  ///
  /// [requireExactOpus] is used where the copy authorizes `1A/10` deletion of
  /// the device file: a WAV's duration proves the audio length but not the
  /// device payload bytes, so only a byte-exact `.opus` qualifies there.
  /// No directory is scanned and each call probes at most a handful of paths.
  Future<String?> _resolveCompleteOfflineCopy(
    OfflineFileEntry entry, {
    _OfflineDeleteClaim? claim,
    bool requireExactOpus = false,
  }) async {
    final id = entry.fileId;
    final candidates = <String>[];
    void addPath(String? path) {
      if (path == null || path.isEmpty) return;
      if (ExportCatalog.fileIdFromPath(path) != id) return;
      if (candidates.contains(path)) return;
      candidates.add(path);
    }

    if (claim != null &&
        entry.payloadBytes > 0 &&
        claim.deviceId == _currentDeviceId &&
        claim.manifestBytes == entry.payloadBytes) {
      addPath(claim.exactPath);
      addPath(claim.opusPath);
      addPath(p.join(p.dirname(claim.exactPath), '$id.opus'));
      addPath(p.join(p.dirname(claim.opusPath), '$id.opus'));
    }
    final catalogPath = localPathsByFileId[id];
    addPath(catalogPath);
    if (catalogPath != null) {
      addPath(p.join(p.dirname(catalogPath), '$id.opus'));
    }

    for (final path in candidates) {
      if (requireExactOpus && !p.basename(path).endsWith('.opus')) continue;
      if (await _isCompleteLocalExportFile(entry, path)) return path;
    }
    return null;
  }

  /// Whether [path] is a byte- or duration-exact local copy of [file].
  ///
  /// `.opus.bin` is deliberately not accepted: it is only the Wi-Fi raw
  /// fallback for an undecrypted stream, not a playable local recording. A
  /// length-equal ciphertext must trigger a real re-download, never count as
  /// "already exported".
  Future<bool> _isCompleteLocalExportFile(
    OfflineFileEntry file,
    String path,
  ) async {
    final name = p.basename(path);
    if (file.payloadBytes <= 0) return false;
    if (name.endsWith('.opus.bin')) return false;
    final facts = _localFileFactsFor(path, fresh: true);
    if (facts == null) return false;
    return _matchesExactLocalCopy(
      name: name,
      length: facts.length,
      wavDurationMs: facts.wavDurationMs,
      file: file,
    );
  }

  Future<Directory> _localExportDirectory() => AppPaths.exportsDirectory();

  /// Reloads the local export catalog.
  ///
  /// Returns `false` only when the load threw (the tab then keeps its old rows
  /// and flags `localLibraryLoadFailed`). A scan aborted because a cleanup took
  /// over returns `true`: nothing failed, the old rows are deliberately kept,
  /// and a user pull must not claim the list is stale for that reason.
  Future<bool> _loadLocalExports({bool notify = true}) async {
    // The cleanup owns the catalogue while it runs; a scan started just before
    // must not apply results that would re-add a WAV the cleanup deleted.
    if (_wavCleanupRunning) return true;
    localLibraryLoaded = false;
    localLibraryLoadFailed = false;
    if (notify) notifyListeners();
    try {
      final dir = await _localExportDirectory();
      if (!await dir.exists()) {
        // Nothing under the export directory can still exist; keeping the old
        // registry would make the delete dialog promise a local copy that is
        // gone (and disable the re-download button for a missing file).
        if (_wavCleanupRunning) {
          localLibraryLoaded = true;
          if (notify) notifyListeners();
          return true;
        }
        _replaceExportedPaths(const []);
        _installMissingLocalDirectorySnapshot(dir.path);
        _wavCleanupLabels.clear();
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      final paths = <String>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (ExportCatalog.isSupportedExportPath(name)) {
          paths.add(entity.path);
        }
      }
      final scanHook = localExportScanHook;
      if (scanHook != null) await scanHook();
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      // A scan is the catalog's source of truth, not a union: a recording
      // deleted outside the app must stop showing as "已下载". Entries the scan
      // did not see are kept only while their file still exists (a live stream
      // or a WAV conversion may have registered one while the directory was
      // being read).
      final scanned = paths.toSet();
      final kept = <String>[];
      for (final path in exportedPaths) {
        if (scanned.contains(path)) continue;
        try {
          if (await File(path).exists()) kept.add(path);
        } catch (_) {}
      }
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      final catalogPaths = [...kept, ...paths];
      _replaceExportedPaths(catalogPaths);
      _installLocalDirectorySnapshot(dir.path, catalogPaths);
      final wavIds = paths
          .where((path) => path.endsWith('.wav'))
          .map(ExportCatalog.fileIdFromPath)
          .whereType<int>()
          .toSet();
      final markerLabels = await _readWavCleanupMarkers(dir, paths, wavIds);
      if (_wavCleanupRunning) {
        localLibraryLoaded = true;
        if (notify) notifyListeners();
        return true;
      }
      // A marker whose Opus bytes still match re-applies the deleted WAV's
      // label. Catalogue loading deliberately performs no `.opus → .wav`
      // pre-generation: WAV is not required for playback/share/duration,
      // automatic WAV only belongs to the finalize/pull/Wi-Fi paths while
      // `autoGenerateWav` is on, and the explicit export is triggered by
      // `exportLocalAsWav`.
      _wavCleanupLabels.removeWhere((id, _) => !markerLabels.containsKey(id));
      for (final entry in markerLabels.entries) {
        if (entry.value.isNotEmpty) {
          _wavCleanupLabels[entry.key] = entry.value;
        } else {
          _wavCleanupLabels.remove(entry.key);
        }
      }
      localLibraryLoaded = true;
      if (notify) notifyListeners();
      return true;
    } catch (error) {
      debugPrint('[Exports] load local catalog failed: $error');
      // The tab must leave its loading state and show a retryable failure
      // instead of claiming the library is empty.
      localLibraryLoaded = true;
      localLibraryLoadFailed = true;
      if (notify) notifyListeners();
      return false;
    }
  }

  /// Returns `{fileId: wavLabel}` for Opus-only ids whose cleanup marker still
  /// matches the current Opus fingerprint.
  Future<Map<int, String>> _readWavCleanupMarkers(
    Directory exportsDirectory,
    Iterable<String> paths,
    Set<int> wavIds,
  ) async {
    final opusPathsById = <int, List<String>>{};
    for (final path in paths) {
      if (!path.endsWith('.opus')) continue;
      final id = ExportCatalog.fileIdFromPath(path);
      if (id == null || wavIds.contains(id)) continue;
      (opusPathsById[id] ??= <String>[]).add(path);
    }
    if (opusPathsById.isEmpty) return const {};
    final store = WavCleanupMarkerStore(exportsDirectory);
    final verified = <int, String>{};
    for (final entry in opusPathsById.entries) {
      // The cleanup rule also requires exactly one Opus for the id.
      if (entry.value.length != 1) continue;
      final opusPath = entry.value.single;
      final marker = await store.read(entry.key);
      if (marker == null) continue;
      final fingerprint = await WavCleanup.readOpusFingerprint(File(opusPath));
      if (fingerprint == null || !marker.matches(fingerprint)) continue;
      verified[entry.key] = p.basename(opusPath) == '${entry.key}.opus'
          ? marker.wavLabel
          : '';
    }
    return verified;
  }

  void _rememberFailedBackgroundWavConversion(String path) {
    try {
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.file) return;
      _failedBackgroundWavConversions[path] = _FailedWavConversion(
        fileId: ExportCatalog.fileIdFromPath(path),
        length: stat.size,
        modified: stat.modified,
      );
    } catch (_) {
      // The source vanished while failing; there is nothing to remember.
      _failedBackgroundWavConversions.remove(path);
    }
  }

  void _forgetFailedBackgroundWavConversion(int fileId) {
    _failedBackgroundWavConversions.removeWhere(
      (_, failure) => failure.fileId == fileId,
    );
  }

  /// Copy local recordings and their transcripts to a user-selected folder.
  ///
  /// The saved audio must be playable outside this app: a bare `.opus` frame
  /// stream is muxed to `<stem>.ogg`, WAV/Ogg are copied unchanged, and the
  /// still-encrypted `.opus.bin` is refused per item. The transcript keeps the
  /// same stem (`<stem>.txt`).
  ///
  /// An existing file is never overwritten: the first free name in
  /// `<stem>`, `<stem> (1)`, `<stem> (2)`, … is reserved for the audio and its
  /// transcript together, and `claimedStems` keeps two items of one batch from
  /// sharing a stem. A failure rolls back only the products of its own item,
  /// only inside [destinationPath]; the batch continues and reports it in
  /// `failed`.
  Future<({int audios, int transcripts, List<String> failed})> saveLocalCopies(
    Iterable<String> paths,
    String destinationPath,
  ) async {
    final destination = Directory(destinationPath);
    var audios = 0;
    var transcripts = 0;
    final failed = <String>[];
    final claimedStems = <String>{};

    try {
      if (!await destination.exists()) {
        await destination.create(recursive: true);
      }
    } catch (e) {
      return (audios: 0, transcripts: 0, failed: ['无法写入所选文件夹，请更换位置后重试']);
    }

    for (final path in paths.toSet()) {
      final source = File(path);
      final name = p.basename(path);
      final products = <String>[];
      try {
        _requireFinishedRecording(path);
        if (name.endsWith('.opus.bin')) {
          failed.add('$name：加密文件无法导出');
          continue;
        }
        if (!await source.exists()) throw StateError('录音文件不存在');
        final transcript = transcriptForPath(path)?.trim();
        final wantsTranscript = transcript != null && transcript.isNotEmpty;
        final isOpus = name.endsWith('.opus');
        final baseStem = _audioStem(name);

        // Saving a WAV/Ogg into its own folder is a no-op for the audio. It
        // must not reserve the source name (that would be EEXIST forever), so
        // only the transcript takes a name; a conflict there fails the item.
        if (!isOpus) {
          final selfTarget = p.join(destination.path, name);
          if (p.equals(p.absolute(path), p.absolute(selfTarget))) {
            if (claimedStems.contains(baseStem)) {
              throw StateError('同名文件已存在');
            }
            if (wantsTranscript) {
              final textTarget = File(
                p.join(destination.path, '$baseStem.txt'),
              );
              if (!await _reserveExclusive(textTarget)) {
                throw StateError('同名文件已存在');
              }
              products.add(textTarget.path);
              await _writeTextAtomically(
                textTarget,
                normalizeSttText(transcript),
                products,
              );
              transcripts++;
            }
            claimedStems.add(baseStem);
            audios++;
            continue;
          }
        }

        ({String stem, File audio, File? text})? chosen;
        for (var index = 0; index < _maxSaveStemCandidates; index++) {
          final stem = index == 0 ? baseStem : '$baseStem ($index)';
          if (claimedStems.contains(stem)) continue;
          final audioName = isOpus
              ? '$stem.ogg'
              : (index == 0 ? name : '$stem${p.extension(name)}');
          final audioTarget = File(p.join(destination.path, audioName));
          final textTarget = wantsTranscript
              ? File(p.join(destination.path, '$stem.txt'))
              : null;
          final reserved = <File>[];
          try {
            if (!await _reserveExclusive(audioTarget)) continue;
            reserved.add(audioTarget);
            if (textTarget != null) {
              if (!await _reserveExclusive(textTarget)) continue;
              reserved.add(textTarget);
            }
            chosen = (stem: stem, audio: audioTarget, text: textTarget);
          } finally {
            if (chosen == null) {
              for (final file in reserved.reversed) {
                await _deleteQuietly(file);
              }
            }
          }
          break;
        }
        final target = chosen;
        if (target == null) throw StateError('同名文件已存在');
        claimedStems.add(target.stem);
        products.add(target.audio.path);
        if (target.text != null) products.add(target.text!.path);

        if (isOpus) {
          await OggOpus.writePlayableTo(path, target.audio.path);
        } else {
          await _copyFileAtomically(source, target.audio.path, products);
        }
        audios++;
        final textTarget = target.text;
        if (textTarget != null) {
          await _writeTextAtomically(
            textTarget,
            normalizeSttText(transcript!),
            products,
          );
          transcripts++;
        }
      } catch (e) {
        await _rollbackProducts(products, destination);
        failed.add('$name：无法保存，请重试');
      }
    }

    statusMessage = failed.isEmpty
        ? '已另存 $audios 个录音、$transcripts 份转写'
        : '另存完成：$audios 个录音，${failed.length} 个失败';
    errorMessage = failed.isEmpty ? null : failed.join('\n');
    notifyListeners();
    return (audios: audios, transcripts: transcripts, failed: failed);
  }

  /// Materialize the selected recordings and transcript sidecars for the
  /// platform share sheet (AirDrop, Save to Files, and other apps on iOS).
  ///
  /// Every audio entry handed out is playable: a bare `.opus` frame stream is
  /// muxed to `<stem>.ogg` in the share directory, WAV/Ogg keep their own
  /// path, and a `.opus.bin` ciphertext is never shared. The transcript is
  /// written as `<stem>.txt` next to it.
  ///
  /// Sharing is all-or-nothing: every selected path is checked for an active
  /// take before anything is written (and re-checked per item), and if any
  /// item cannot be prepared, every file created by this call — `.ogg`, the
  /// transcript and their temporaries — is removed before a
  /// [LocalSharePreparationException] carries the per-item reasons. An
  /// audio-locked take still throws [StateError] without leaving products.
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) async {
    final selected = paths.toSet();
    // Reject as a batch before the first product exists: a locked take used to
    // leave the earlier items' .ogg/.txt behind when it threw mid-loop.
    for (final path in selected) {
      _requireFinishedRecording(path);
    }

    final result = <String>[];
    final created = <String>[];
    final failed = <String>[];
    final sidecarDir = await AppPaths.ensureShareDirectory();
    var committed = false;
    try {
      for (final path in selected) {
        // A take may become active while an earlier item is being prepared.
        _requireFinishedRecording(path);
        final audio = File(path);
        if (!await audio.exists()) continue;
        final name = p.basename(path);
        if (name.endsWith('.opus.bin')) {
          failed.add('$name：加密文件无法导出');
          continue;
        }
        final stem = _audioStem(name);
        if (name.endsWith('.opus')) {
          final oggPath = p.join(sidecarDir.path, '$stem.ogg');
          try {
            await OggOpus.writePlayableTo(path, oggPath);
          } catch (_) {
            failed.add('$name：无法生成可播放文件');
            continue;
          }
          created.add(oggPath);
          result.add(oggPath);
        } else {
          result.add(path);
        }

        final transcript = transcriptForPath(path)?.trim();
        if (transcript == null || transcript.isEmpty) continue;
        final sidecar = File(p.join(sidecarDir.path, '$stem.txt'));
        try {
          await _writeTextAtomically(
            sidecar,
            normalizeSttText(transcript),
            created,
          );
        } catch (_) {
          failed.add('$name：无法写入转写');
          continue;
        }
        created.add(sidecar.path);
        result.add(sidecar.path);
      }

      if (failed.isNotEmpty) throw LocalSharePreparationException(failed);
      if (result.isEmpty) throw StateError('录音文件不存在');
      committed = true;
      return result;
    } finally {
      if (!committed) {
        await _rollbackProducts(created, sidecarDir);
      }
    }
  }

  /// `1783_周会.opus` → `1783_周会`; used to pair the playable audio and its
  /// transcript sidecar for save/share.
  static String _audioStem(String name) =>
      name.replaceFirst(RegExp(r'\.(?:wav|ogg|opus(?:\.bin)?)$'), '');

  /// Reserves [target] with an exclusive zero-byte create.
  ///
  /// Returns `false` only for `EEXIST` (the name is taken); every other
  /// filesystem error is rethrown so it fails its own item instead of walking
  /// the candidate list as if the name were free.
  Future<bool> _reserveExclusive(File target) async {
    try {
      await target.create(exclusive: true);
      return true;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == _eexistErrno) return false;
      rethrow;
    }
  }

  /// Reserves a unique sibling scratch file next to [target] and records it
  /// in [created] so a failed item can remove it.
  Future<File> _reserveTempNear(File target, List<String> created) async {
    for (var attempt = 0; attempt < _maxTempCandidates; attempt++) {
      final candidate = File(
        attempt == 0 ? '${target.path}.tmp' : '${target.path}.tmp.$attempt',
      );
      if (!await _reserveExclusive(candidate)) continue;
      created.add(candidate.path);
      return candidate;
    }
    throw StateError('无法创建临时文件');
  }

  /// Copies [source] onto the already-reserved [targetPath] through a unique
  /// scratch file. The placeholder at [targetPath] is replaced only by the
  /// final rename; a failed copy leaves no half-written user-visible file.
  Future<void> _copyFileAtomically(
    File source,
    String targetPath,
    List<String> created,
  ) async {
    final temp = await _reserveTempNear(File(targetPath), created);
    try {
      await source.copy(temp.path);
      await temp.rename(targetPath);
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  /// Writes [text] onto the already-reserved [target] through a unique
  /// scratch file, with the same rename-over-placeholder contract as
  /// [_copyFileAtomically].
  Future<void> _writeTextAtomically(
    File target,
    String text,
    List<String> created,
  ) async {
    final temp = await _reserveTempNear(target, created);
    try {
      await temp.writeAsString(text, flush: true);
      await temp.rename(target.path);
    } catch (_) {
      await _deleteQuietly(temp);
      rethrow;
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Removes the products of one failed save/share, newest first.
  ///
  /// Only paths inside [root] are touched: the source recording and anything
  /// outside the selected destination/share directory are never deleted.
  Future<void> _rollbackProducts(List<String> created, Directory root) async {
    final base = p.absolute(root.path);
    for (final path in created.reversed) {
      if (!p.isWithin(base, p.absolute(path))) continue;
      await _deleteQuietly(File(path));
    }
  }

  /// Proves [dirPath] is a directory the delete batch can unlink from.
  ///
  /// `Directory.list` needs read permission only: a directory with mode
  /// `0600`, `0400` or `0640` still yields its entry names, while nothing
  /// inside can be stat'ed, opened or unlinked, and `File.delete()` reports
  /// `PathNotFoundException` for a file that is still there. Draining the
  /// listing therefore exercises search access and keeps the two exceptions
  /// the caller distinguishes unchanged: a missing directory still throws
  /// [PathNotFoundException] (stale row), mode `0300` (write+search, no
  /// readdir) throws [PathAccessException] (access refusal).
  ///
  /// The stat then requires a real directory with at least one write bit
  /// (`0x92`) and one search/execute bit (`0x49`); `0600`/`0400`/`0640` (no
  /// search) and `0500` (no write) fail here with a [FileSystemException]
  /// before any unlink. Deliberately no probe entry is created, so a directory
  /// whose ACL allows `add_subdirectory` but denies `delete_child` cannot
  /// leave a `.delete-probe*` behind.
  Future<void> _assertExportDirectoryDeletable(String dirPath) async {
    // Missing -> PathNotFoundException; mode 0300 -> PathAccessException.
    await Directory(dirPath).list(followLinks: false).drain<void>();
    final stat = await FileStat.stat(dirPath);
    final mode = stat.mode;
    final anyWrite = (mode & 0x92) != 0;
    final anyExec = (mode & 0x49) != 0;
    if (stat.type != FileSystemEntityType.directory || !anyWrite || !anyExec) {
      throw FileSystemException(
        'local export directory is not writable/searchable '
        '(mode=0o${mode.toRadixString(8)})',
        dirPath,
      );
    }
  }

  /// All first-level App-written names belonging to [id] beside [path].
  ///
  /// The scan is deliberately non-recursive: `.quarantine/` and
  /// `.wav-cleanup/` are subdirectories, so their contents can never be
  /// reached. The deterministic names are also added, including the selected
  /// stem's labelled derivatives (`<stem>.ogg` etc.), so the set does not
  /// depend on which names happened to exist during the listing.
  ///
  /// A directory that cannot be listed throws instead of returning a partial
  /// set: `deleteLocalExports` must refuse the whole batch before it revokes a
  /// claim or deletes anything. It never widens the delete set beyond
  /// [LocalExportDerivatives].
  Future<Set<String>> _logicalPathsForExplicitDelete(
    String path,
    int? id,
  ) async {
    final dirPath = p.dirname(path);
    final candidates = <String>{path};
    if (id == null) {
      // `isSupportedExportPath` accepts any run of digits, but an oversized
      // run makes `fileIdFromPath` return null. There is no id whose
      // derivatives could be matched, so the listing is a readability probe
      // only: an unreadable/missing directory still refuses the whole batch,
      // while a readable one deletes just the selected path.
      await Directory(dirPath).list(followLinks: false).drain<void>();
      return candidates;
    }
    await for (final entity in Directory(dirPath).list(followLinks: false)) {
      if (entity is! File) continue;
      if (LocalExportDerivatives.isOwnedName(p.basename(entity.path), id)) {
        candidates.add(entity.path);
      }
    }
    for (final name in LocalExportDerivatives.explicitDeleteNames(
      p.basename(path),
      id,
    )) {
      candidates.add(p.join(dirPath, name));
    }
    return candidates;
  }

  /// Deletes the old stem's `.ogg` cache after a successful rename.
  ///
  /// Sidecars are regenerable; moving them would need a second no-replace
  /// reservation after the main rename and could not be rolled back. Deleting
  /// is best effort and never changes the rename result. A `.wav` rename owns
  /// no sidecar, so it does not touch the sibling `.opus` cache.
  Future<void> _deleteStaleSidecarsForRename(
    String dirPath,
    String oldName,
  ) async {
    final stems = LocalExportDerivatives.sidecarStemsForSource(oldName);
    if (stems.isEmpty) return;
    // The plain cache and its `.tmp` scratch have deterministic names, so they
    // are removed even when the directory cannot be listed. Each delete is
    // best effort: one failure cannot skip the others or fail the rename.
    for (final stem in stems) {
      await _deleteQuietly(File(p.join(dirPath, '$stem.ogg')));
      await _deleteQuietly(File(p.join(dirPath, '$stem.ogg.tmp')));
    }
    try {
      await for (final entity in Directory(dirPath).list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (stems.any(
          (stem) => LocalExportDerivatives.isSidecarForStem(name, stem),
        )) {
          await _deleteQuietly(entity);
        }
      }
    } on FileSystemException {
      // Only the numbered `.ogg.tmp.N` scratch names need the listing; the
      // deterministic names above are already gone, and the cache rebuilds on
      // the next play.
    }
  }

  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final selected = paths.toSet();
    // D24: an export / Wi‑Fi session / auto transfer / BLE pull owns the
    // catalog and the wire. Refuse the whole batch before touching any file.
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      errorMessage = mutationBlocked;
      notifyListeners();
      return (
        deleted: 0,
        failed: [
          for (final path in selected) '${p.basename(path)}：$mutationBlocked',
        ],
      );
    }
    // A dropped App take may still be open on the device. Its local mirror is
    // the only copy; deleting it would also drop the session that keeps the
    // activity bar alive, so refuse until a probe/stop resolves the device.
    // Local transcription: the whole batch is refused when it contains the
    // file being transcribed (deleted 0), keeping the all-or-nothing contract.
    final transcribingFailures = <String>[];
    for (final path in selected) {
      final reason = _localTranscriptionBlockedReason(
        fileId: ExportCatalog.fileIdFromPath(path),
        path: path,
      );
      if (reason != null) {
        transcribingFailures.add('${p.basename(path)}：$reason');
      }
    }
    if (transcribingFailures.isNotEmpty) {
      errorMessage = '正在转写录音，请稍后重试';
      notifyListeners();
      return (deleted: 0, failed: transcribingFailures);
    }
    final current = _currentRecording;
    if (deviceTakeMayBeOpen && current != null) {
      final unknownFailures = <String>[
        for (final path in selected)
          if ((ExportCatalog.fileIdFromPath(path) != null &&
                  ExportCatalog.fileIdFromPath(path) == current.fileId) ||
              current.path == path)
            '${p.basename(path)}：录音状态待确认，请先结束录音',
      ];
      if (unknownFailures.isNotEmpty) {
        errorMessage = '录音状态待确认，请先结束录音';
        notifyListeners();
        return (deleted: 0, failed: unknownFailures);
      }
    }
    // All-or-nothing pre-check: a take that is still active (recording or
    // paused) must never lose its local copy, and a partially applied batch
    // would leave the catalog inconsistent.
    final lockedFailures = <String>[];
    for (final path in selected) {
      if (_isRecordingAudioLocked(ExportCatalog.fileIdFromPath(path), path)) {
        lockedFailures.add('${p.basename(path)}：录音保存后再删除');
      }
    }
    if (lockedFailures.isNotEmpty) {
      errorMessage = '录音保存后再删除';
      notifyListeners();
      return (deleted: 0, failed: lockedFailures);
    }
    final selectedIds = <int>{};
    for (final path in selected) {
      final id = ExportCatalog.fileIdFromPath(path);
      if (id != null) selectedIds.add(id);
    }
    // A written `1A/10` has no fileId on its ACK, so its outcome must resolve
    // before this batch may remove the local copy the confirmation inventory
    // is about to compare against. Refuse the whole batch, not just that id.
    const deletePendingReason = '设备端删除确认中，请稍后重试';
    bool hasWrittenDelete() => selectedIds.any(
      (id) => _pendingDeviceDeletes[id]?.deleteWritten ?? false,
    );
    if (hasWrittenDelete()) {
      errorMessage = deletePendingReason;
      notifyListeners();
      return (
        deleted: 0,
        failed: [
          for (final path in selected)
            '${p.basename(path)}：$deletePendingReason',
        ],
      );
    }
    final removed = <String>{};
    // Selected paths/ids that did not fully delete. Their catalogue row,
    // transcript and device-delete intent (claim/pending/status) must stay:
    // the local copy is still there, so dropping the intent would silently
    // keep the device file for a local delete that never happened.
    final failedSelectedPaths = <String>{};
    final failedIds = <int>{};
    var deleted = 0;
    final failed = <String>[];

    // Fail closed before any listing or mutation. A directory that can be
    // listed but not searched (mode `0600`/`0400`/`0640`) still exposes entry
    // names, yet every unlink inside it reports the file missing and
    // `File.exists()` answers false; the old loop then skipped the delete and
    // still counted a success. Require list+write+search access for every
    // selected directory first. If any check fails, the batch cannot remove
    // the selected files: nothing is listed for deletion, no claim is revoked
    // and no transcript/catalog entry changes. Once the checks pass, resolve
    // the complete same-id sibling set for every selected path; an unlistable
    // directory is likewise a whole-batch refusal.
    const inaccessibleExportDirReason =
        '本地录音目录暂时不可访问，未删除任何录音；请检查权限后重试';
    final logicalPathsByPath = <String, Set<String>>{};
    var probingDirectories = true;
    try {
      for (final path in selected) {
        await _assertExportDirectoryDeletable(p.dirname(path));
      }
      probingDirectories = false;
      for (final path in selected) {
        logicalPathsByPath[path] = await _logicalPathsForExplicitDelete(
          path,
          ExportCatalog.fileIdFromPath(path),
        );
      }
    } on PathNotFoundException catch (error) {
      // The parent directory (or the row itself) is gone: this is a stale
      // catalogue entry, not a permission problem the user could repair.
      const missingExportReason = '文件已不存在，请刷新列表';
      stderr.writeln(
        '[MicMode] explicit delete refused: local export no longer exists '
        '(${error.path}); no file or claim was changed',
      );
      errorMessage = missingExportReason;
      notifyListeners();
      return (
        deleted: 0,
        failed: [
          for (final path in selected)
            '${p.basename(path)}：$missingExportReason',
        ],
      );
    } on FileSystemException catch (error) {
      stderr.writeln(
        probingDirectories
            ? '[MicMode] explicit delete refused: local export directory is '
                  'not writable/searchable (write/search permission): '
                  '${error.message}; no file or claim was changed'
            : '[MicMode] explicit delete refused: local export directory '
                  'cannot be listed (${error.message}); no file or claim was '
                  'changed',
      );
      errorMessage = inaccessibleExportDirReason;
      notifyListeners();
      return (
        deleted: 0,
        failed: [
          for (final path in selected)
            '${p.basename(path)}：$inaccessibleExportDirReason',
        ],
      );
    }

    // The unlink and the revoke share the device-delete lock: a claim created
    // by a flush (always under this lock) must never land after the local copy
    // it refers to was removed. The lock is held for the whole batch, and a
    // claim/pending delete is revoked only after every selected path has been
    // processed, so a failed path keeps its intent and no claim can appear in
    // the window opened by removing a local copy. The revocation and its
    // `_persistSettings` stay inside the lock as well.
    final refusal = await _withDeviceDeleteLock(() async {
      if (hasWrittenDelete()) return deletePendingReason;

      for (final path in selected) {
        final id = ExportCatalog.fileIdFromPath(path);
        final logicalPaths = logicalPathsByPath[path]!;
        // A running conversion/download still owns its scratch file. Leave
        // that one to the existing stale-partial cleanup instead of pulling
        // it out from under the writer; there is no new wait or retry here.
        final skipPartials = id != null && _partialCleanupBusyForId(id);
        try {
          _requireFinishedRecording(path);
          if (playingPath == path || (id != null && playingFileId == id)) {
            await stopPlayback();
          }
          final cleanedCandidates = <String>[];
          for (final candidate in logicalPaths) {
            if (skipPartials &&
                LocalExportDerivatives.isPartName(p.basename(candidate))) {
              continue;
            }
            // `File.exists()` reports false for EACCES, and `delete()` reports
            // `PathNotFoundException` for a file that is still present when
            // the directory lost search permission after the pre-check. Delete
            // directly, then re-check only a `PathNotFoundException` with a
            // read-only open (never a create): if the open also reports the
            // file missing it was really gone (a stale selected row still
            // counts as deleted); a successful open proves the delete lied,
            // and a `PathAccessException` means the answer is unknown. Both
            // failures reach the per-path catch below and keep the file, its
            // catalogue row, transcript and device-delete intent.
            try {
              await File(candidate).delete();
            } on PathNotFoundException {
              RandomAccessFile? handle;
              try {
                handle = await File(candidate).open(mode: FileMode.read);
              } on PathNotFoundException {
                // Truly absent: nothing to remove.
              } finally {
                await handle?.close();
              }
              if (handle != null) {
                throw FileSystemException(
                  'file still exists after a delete reported it missing',
                  candidate,
                );
              }
            }
            cleanedCandidates.add(candidate);
          }
          // Only a path whose every logical candidate was removed (or already
          // gone) may drop its metadata. Any failure above skips this block,
          // so a surviving file keeps its transcript, duration and cache.
          for (final candidate in cleanedCandidates) {
            _tombstoneTranscriptPath(candidate);
            transcriptsByPath.remove(candidate);
            speakerAliasesByPath.remove(candidate);
            _localDurations.remove(candidate);
            _localFileFacts.remove(candidate);
          }
          if (id != null) {
            _tombstoneTranscriptFileId(id);
            transcriptsByFileId.remove(id);
            speakerAliasesByFileId.remove(id);
            // A deleted local export must not leave a marker that could later
            // suppress conversion for this id.
            await (await _wavMarkerStore()).remove(id);
            _wavCleanupLabels.remove(id);
          }
          final key = _recordingKey(path: path);
          if (_transcriptsLoadPending) {
            _transcriptDeletedMetadataKeys.add(key);
            _transcriptDeletedTranslationKeys.add(key);
          }
          _transcriptMetadata.remove(key);
          _recordingTranslations.remove(key);
          _recordingSessions.removeWhere(
            (_, session) =>
                id != null && session.fileId == id || session.path == path,
          );
          removed.add(path);
          deleted++;
        } catch (error) {
          failedSelectedPaths.add(path);
          if (id != null) failedIds.add(id);
          failed.add('${p.basename(path)}：无法删除，请稍后重试');
        }
      }
      // Every selected path is resolved now. Only ids whose local copies are
      // all gone lose their delete intent; a failed id keeps its claim,
      // pending delete and status untouched. `_persistSettings` stays under
      // the lock, so the no-claim window never reopens before the revocation
      // is durable.
      final revoked = <int>{};
      for (final id in selectedIds) {
        if (failedIds.contains(id)) continue;
        final claim = _offlineDeleteClaims.remove(id);
        final candidate = _pendingDeviceDeletes.remove(id);
        if (claim == null && candidate == null) continue;
        revoked.add(id);
        // The local copy is going away, so the device copy is kept: dropping
        // the intent is fail-closed (the device file survives) and no later
        // claim-only/auto transfer may re-download and delete it.
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim?.deviceId ?? candidate?.deviceId,
        );
        stderr.writeln(
          '[MicMode] revoke device delete for $id: its local export is '
          'being deleted',
        );
      }
      if (revoked.isNotEmpty) {
        await _persistSettings();
        if (_pendingDeviceDeletes.isEmpty) {
          _deviceDeleteRetryAttempts = 0;
          _deviceDeleteRetryTimer?.cancel();
          _deviceDeleteRetryTimer = null;
        }
      }
      return null;
    });
    if (refusal != null) {
      errorMessage = refusal;
      notifyListeners();
      return (
        deleted: 0,
        failed: [for (final path in selected) '${p.basename(path)}：$refusal'],
      );
    }

    final remaining = exportedPaths.where((path) {
      // A failed selected row must stay listed, and it does not license
      // dropping its siblings: only an id whose selected paths all succeeded
      // disappears as a whole (the catalogue keeps one preferred row per id).
      if (failedSelectedPaths.contains(path)) return true;
      if (removed.contains(path)) return false;
      final id = ExportCatalog.fileIdFromPath(path);
      if (id == null) return true;
      final removedId = removed.any(
        (item) => ExportCatalog.fileIdFromPath(item) == id,
      );
      if (!removedId) return true;
      // Same id: at least one selected row was removed, but another selected
      // row failed. Keep the remaining rows so a surviving file keeps its
      // catalogue entry (exact failed kept, exact succeeded already dropped,
      // non-selected siblings kept).
      return failedIds.contains(id);
    }).toList();
    _replaceExportedPaths(remaining);
    // A user delete must show up in the storage strip at once, not after the
    // throttle window. Kept outside `_replaceExportedPaths`: the batch rename
    // walks it per item and an immediate refresh there would be O(n²).
    _scheduleLocalStorageRefresh(immediate: true);
    if (expandedLocalPath != null && selected.contains(expandedLocalPath)) {
      expandedLocalPath = null;
    }
    await _persistTranscripts();
    statusMessage = failed.isEmpty
        ? '已删除 $deleted 个本地录音'
        : '已删除 $deleted 个录音，${failed.length} 个失败';
    errorMessage = failed.isEmpty ? null : failed.join('\n');
    notifyListeners();
    return (deleted: deleted, failed: failed);
  }

  /// Renames one local export without touching persistence.
  ///
  /// The target keeps the recording id prefix and the original suffix (`.wav`,
  /// `.opus`, `.opus.bin`). The rename is no-replace: a different file already
  /// using the target name makes this fail instead of being overwritten. The
  /// only exception is a case-only rename of the same inode on a
  /// case-insensitive volume.
  ///
  /// On success all in-memory metadata moves to [newPath]. [persist] writes
  /// the transcript store once; batch callers keep it false and persist after
  /// the whole batch.
  Future<({String? newPath, String? failure})> renameLocalExportCore(
    String path,
    String label, {
    bool persist = false,
  }) async {
    // Validation is the first step, exactly like the dialog preview.
    final targetName = ExportCatalog.renamedFileName(path, label);
    final targetPath = p.join(p.dirname(path), targetName);

    // A running local transcription reads this exact recording; moving it
    // would break the per-chunk stat proof. Other recordings stay free.
    final transcribing = _localTranscriptionBlockedReason(
      fileId: ExportCatalog.fileIdFromPath(path),
      path: path,
    );
    if (transcribing != null) {
      return (newPath: null, failure: transcribing);
    }
    if (_isRecordingAudioLocked(ExportCatalog.fileIdFromPath(path), path)) {
      return (newPath: null, failure: '录音正在使用');
    }
    final source = File(path);
    if (!await source.exists()) {
      return (newPath: null, failure: '文件不存在');
    }
    if (targetPath == path) {
      return (newPath: path, failure: null);
    }

    var caseOnlyRename = false;
    try {
      if (await File(targetPath).exists()) {
        // Same inode = the target is this very file under another case; that
        // is the one allowed "existing target". A different inode is a real
        // conflict and must never be overwritten. A hard link under another
        // name is the same inode too, but renaming onto it is a no-op, so it
        // is not a case-only rename and stays a conflict.
        if (!await _sameFile(source.path, targetPath) ||
            !_isSameNameIgnoringCase(source.path, targetPath)) {
          return (newPath: null, failure: '同名文件已存在');
        }
        caseOnlyRename = true;
      }
    } on FileSystemException {
      // The target disappeared between exists() and identical(); the
      // exclusive reservation below settles the race without overwriting.
    }

    final id = ExportCatalog.fileIdFromPath(path);
    if (playingPath == path || (id != null && playingFileId == id)) {
      await stopPlayback();
    }

    final renameFailure = await _renameNoReplace(
      source,
      targetPath,
      caseOnly: caseOnlyRename,
    );
    if (renameFailure != null) {
      return (newPath: null, failure: renameFailure);
    }

    // The sidecar cache still carries the old stem. It is regenerable, so a
    // best-effort delete is safer than a second no-replace reservation that
    // could fail after the main rename already succeeded.
    await _deleteStaleSidecarsForRename(
      p.dirname(targetPath),
      p.basename(path),
    );

    // The filesystem operation succeeded; from here on only in-memory maps
    // move (no rollback is possible or attempted).
    _recordTranscriptRename(path, targetPath);
    final transcript = transcriptsByPath.remove(path);
    if (transcript != null) transcriptsByPath[targetPath] = transcript;
    final aliases = speakerAliasesByPath.remove(path);
    if (aliases != null) speakerAliasesByPath[targetPath] = aliases;
    for (final session in _recordingSessions.values) {
      if (session.path == path) session.path = targetPath;
    }
    final cachedDuration = _localDurations.remove(path);
    if (cachedDuration != null) _localDurations[targetPath] = cachedDuration;
    // The old name no longer exists; the renamed file is re-stat'ed on first
    // use (its length/mtime are unchanged, but the cache key is the path).
    _localFileFacts.remove(path);
    final renamedPaths = exportedPaths
        .map((item) => item == path ? targetPath : item)
        .toList();
    _replaceExportedPaths(renamedPaths);
    if (expandedLocalPath == path) expandedLocalPath = targetPath;

    if (persist) await _persistTranscripts();
    return (newPath: targetPath, failure: null);
  }

  Future<String> renameLocalExport(String path, String label) async {
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      errorMessage = mutationBlocked;
      notifyListeners();
      throw StateError(mutationBlocked);
    }

    final result = await renameLocalExportCore(path, label, persist: true);
    final failure = result.failure;
    if (failure != null) {
      // Keep the established single-rename copy for an active take; the batch
      // result model uses the more direct `录音正在使用`.
      throw StateError(failure == '录音正在使用' ? '录音保存后再试' : failure);
    }
    final targetPath = result.newPath!;
    if (targetPath == path) return path;

    statusMessage = '已重命名为 ${p.basename(targetPath)}';
    errorMessage = null;
    _scheduleLocalStorageRefresh(immediate: true);
    notifyListeners();
    return targetPath;
  }

  /// Exports the raw `.opus` at [path] as a derived WAV on explicit request.
  ///
  /// Unlike the automatic paths this is never gated by [autoGenerateWav]: the
  /// user asked for exactly this file. The recording is locked through the
  /// existing [_finalizingRecordings] set before the first await, so delete,
  /// rename, playback, reset and WAV cleanup keep their fail-closed checks
  /// while the conversion runs. The raw `.opus` is read-only here; a failed
  /// conversion leaves it registered and playable.
  Future<String> exportLocalAsWav(String path) async {
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      errorMessage = mutationBlocked;
      notifyListeners();
      throw StateError(mutationBlocked);
    }
    if (!path.endsWith('.opus')) throw StateError('无法导出 WAV，请重试');
    final id = ExportCatalog.fileIdFromPath(path);
    if (_isRecordingAudioLocked(id, path)) throw StateError('录音保存后再试');
    final key = _recordingKey(fileId: id, path: path);
    _finalizingRecordings.add(key);
    notifyListeners();
    try {
      if (!await File(path).exists()) throw StateError('文件不存在');
      final produced = await _convertExportToWav(path);
      if (produced == path) {
        // _convertExportToWav logged the cause and left its fixed playback
        // reason in errorMessage; replace it with this action's copy.
        errorMessage = '无法导出 WAV，请重试';
        notifyListeners();
        throw StateError('无法导出 WAV，请重试');
      }
      statusMessage = '已导出 ${p.basename(produced)}';
      if (errorMessage == '无法导出 WAV，请重试') errorMessage = null;
      notifyListeners();
      return produced;
    } finally {
      _finalizingRecordings.remove(key);
      notifyListeners();
    }
  }

  /// Renames a batch of local exports serially, skipping and reporting
  /// conflicts instead of overwriting.
  ///
  /// [persist] is intentionally not exposed: metadata is written once after
  /// every item, including when some items fail. There is no cross-file
  /// rollback, and unchanged items are counted separately from failures.
  ///
  /// [onProgress] is called after every item with the number of items handled
  /// so far (1-based) and the total. The batch stays strictly serial.
  Future<BatchRenameOutcome> renameLocalExports(
    List<({String path, String label})> items, {
    void Function(int done, int total)? onProgress,
  }) async {
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      errorMessage = mutationBlocked;
      notifyListeners();
      return BatchRenameOutcome(
        renamed: 0,
        unchanged: 0,
        failed: [
          for (final item in items)
            BatchRenameFailure(
              path: item.path,
              label: item.label,
              reason: mutationBlocked,
            ),
        ],
        newPaths: const [],
      );
    }
    if (items.isEmpty) {
      return const BatchRenameOutcome(
        renamed: 0,
        unchanged: 0,
        failed: [],
        newPaths: [],
      );
    }

    // Stop playback once up front if any item is the loaded/playing track.
    final playingId = playingFileId;
    final anyPlaying = items.any(
      (item) =>
          playingPath == item.path ||
          (playingId != null &&
              ExportCatalog.fileIdFromPath(item.path) == playingId),
    );
    if (anyPlaying) await stopPlayback();

    var renamed = 0;
    var unchanged = 0;
    final failed = <BatchRenameFailure>[];
    final newPaths = <String>[];

    for (var index = 0; index < items.length; index++) {
      final item = items[index];
      final String targetName;
      try {
        targetName = ExportCatalog.renamedFileName(item.path, item.label);
      } on ArgumentError catch (error) {
        failed.add(
          BatchRenameFailure(
            path: item.path,
            label: item.label,
            reason: '${error.message}',
          ),
        );
        onProgress?.call(index + 1, items.length);
        continue;
      }
      final targetPath = p.join(p.dirname(item.path), targetName);
      if (targetPath == item.path) {
        // Label unchanged (including whitespace-only differences that trim
        // away): not a failure and not a rename.
        unchanged++;
        onProgress?.call(index + 1, items.length);
        continue;
      }

      // D24 is re-evaluated per item: a transfer that starts while the batch
      // is running must not be overtaken by the remaining items. The check is
      // repeated for every item, so the batch resumes if the transfer ends.
      final perItemBlocked = _localMutationBlockedReason;
      if (perItemBlocked != null) {
        failed.add(
          BatchRenameFailure(
            path: item.path,
            label: item.label,
            reason: perItemBlocked,
          ),
        );
        onProgress?.call(index + 1, items.length);
        continue;
      }

      final result = await renameLocalExportCore(
        item.path,
        item.label,
        persist: false,
      );
      if (result.failure != null) {
        failed.add(
          BatchRenameFailure(
            path: item.path,
            label: item.label,
            reason: result.failure!,
          ),
        );
      } else {
        renamed++;
        newPaths.add(result.newPath!);
      }
      onProgress?.call(index + 1, items.length);
    }

    // One write for the whole batch, even when nothing changed or some items
    // failed.
    await _persistTranscripts();
    // One recount for the whole batch: `renameLocalExportCore` only throttles
    // (it calls `_replaceExportedPaths`), so without this the strip could lag
    // behind a user action by a full window.
    _scheduleLocalStorageRefresh(immediate: true);

    final parts = <String>[];
    if (renamed > 0) parts.add('已重命名 $renamed 个录音');
    if (unchanged > 0) parts.add('$unchanged 个未修改');
    if (failed.isNotEmpty) parts.add('${failed.length} 个失败');
    statusMessage = parts.isEmpty ? '没有需要重命名的录音' : parts.join('，');
    errorMessage = failed.isEmpty
        ? null
        : failed
              .map((item) => '${p.basename(item.path)}：${item.reason}')
              .join('\n');
    notifyListeners();
    return BatchRenameOutcome(
      renamed: renamed,
      unchanged: unchanged,
      failed: failed,
      newPaths: newPaths,
    );
  }

  Future<bool> _sameFile(String a, String b) async {
    try {
      return await FileSystemEntity.identical(a, b);
    } on FileSystemException {
      return false;
    }
  }

  /// True when [a] and [b] sit in the same directory and their base names
  /// differ only by case. A hard link to the same inode under a different
  /// name fails this test, so it can never take the case-only path.
  bool _isSameNameIgnoringCase(String a, String b) {
    if (p.dirname(a) != p.dirname(b)) return false;
    final nameA = p.basename(a);
    final nameB = p.basename(b);
    return nameA != nameB && nameA.toLowerCase() == nameB.toLowerCase();
  }

  /// Moves [source] onto [targetPath] without ever replacing a different
  /// file.
  ///
  /// A case-only rename of the same inode is the documented exception. For
  /// every other rename a zero-byte target is reserved with `exclusive: true`
  /// before calling `rename`; `File.rename` deletes an existing target first,
  /// so the reservation closes the exists()-then-rename TOCTOU window. A
  /// failed rename removes the reservation again.
  Future<String?> _renameNoReplace(
    File source,
    String targetPath, {
    required bool caseOnly,
  }) async {
    if (caseOnly) {
      // Re-check the inode and the case-only shape right before the exception;
      // the target may have been replaced since the pre-check.
      if (!await _sameFile(source.path, targetPath) ||
          !_isSameNameIgnoringCase(source.path, targetPath)) {
        return '同名文件已存在';
      }
      try {
        await source.rename(targetPath);
        return null;
      } on FileSystemException {
        return '无法重命名，请稍后重试';
      }
    }

    final target = File(targetPath);
    try {
      await target.create(exclusive: true);
    } on FileSystemException catch (error) {
      // EEXIST (errno 17 on macOS/Linux) is the only code that means the
      // target name is taken. EACCES/EPERM/ENOSPC/ENOTDIR/EISDIR are real
      // filesystem failures and must not be misreported as a name conflict.
      if (error.osError?.errorCode == _eexistErrno) return '同名文件已存在';
      return '无法重命名，请稍后重试';
    }
    try {
      await source.rename(targetPath);
      return null;
    } catch (_) {
      try {
        await target.delete();
      } catch (_) {}
      return '无法重命名，请稍后重试';
    }
  }

  /// Replaces the whole catalog after a rename or delete.
  ///
  /// The incremental [_registerExportedPaths] fast path only rebuilds
  /// [localPathsByFileId] when at least one path is new; re-registering a list
  /// that was pruned in place looks "already known" and would leave the deleted
  /// file id mapped, so device rows keep claiming a local copy. Clearing both
  /// first makes the rebuild unconditional.
  ///
  /// [localPathsByFileId] must stay the exact `{fileId: path}` projection of
  /// [exportedPaths]: [recordingView] treats a map miss as "no local copy" and
  /// does not scan the list. Keep this clear-then-register pair intact.
  void _replaceExportedPaths(Iterable<String> paths) {
    exportedPaths = [];
    localPathsByFileId.clear();
    _registeredLivePath = null;
    _registerExportedPaths(paths);
    _debugAssertLocalPathIndex();
  }

  /// Registers newly exported paths; called when a new export path is first
  /// seen (rename/delete paths go through [_replaceExportedPaths]).
  ///
  /// Callers that remove paths must use [_replaceExportedPaths] instead.
  ///
  /// When a fresh path arrives, [exportedPaths] and [localPathsByFileId] are
  /// fully rebuilt together so the map is always the `{fileId: path}`
  /// projection of the catalog. Do not update either side alone.
  void _registerExportedPaths(Iterable<String> paths) {
    // Rebuilding the ordered catalog when the path is already listed is pure
    // overhead, so only the first sighting of a path pays for the sort/map
    // rebuild. The realtime caller already filters to first sightings; this
    // stays as a defensive fast path for every other caller.
    final live = exportedPaths.toSet();
    final fresh = <String>[];
    for (final path in paths) {
      if (live.add(path)) fresh.add(path);
    }
    if (fresh.isNotEmpty) {
      exportedPaths = ExportCatalog.newestPathsFirst([
        ...exportedPaths,
        ...fresh,
      ]);
      localPathsByFileId.clear();
      for (final path in exportedPaths) {
        final id = ExportCatalog.fileIdFromPath(path);
        if (id != null) localPathsByFileId[id] = path;
      }
      // The rebuild above is the only point where a 50 Hz caller can drift the
      // two apart; after the first sighting this never runs again, so the
      // assert is per-session, not per-slice.
      _debugAssertLocalPathIndex();
    }
    _localDurations.removeWhere((path, _) => !live.contains(path));
    // Dropped from the catalogue means deleted, renamed or quarantined; drop
    // its cached facts too. A path that is still listed keeps its entry and is
    // re-validated by length+mtime on every use.
    _localFileFacts.removeWhere((path, _) => !live.contains(path));
    _invalidateAllLocalFacts();
    // Keep the cached local size fresh without blocking the caller.
    _scheduleLocalStorageRefresh();
  }

  /// Debug-only check that [localPathsByFileId] is the exact
  /// `{fileId: path}` projection of [exportedPaths].
  ///
  /// [recordingView] resolves a fileId-only row from the map alone, so a drift
  /// would silently present a real local copy as "not downloaded". The
  /// comparison deliberately uses [ExportCatalog.fileIdFromPath] directly —
  /// the same parser the rebuild uses and the one [fileIdFromPath] delegates
  /// to. If that delegation ever gains a different parser, this premise is
  /// broken and the assert must be revisited, not removed.
  ///
  /// Cost is O(E) and only paid when the catalog is rebuilt (first sighting of
  /// a live path, rename or delete), never on the [recordingView] hot path.
  void _debugAssertLocalPathIndex() {
    assert(
      () {
        final expected = <int, String>{};
        for (final path in exportedPaths) {
          final id = ExportCatalog.fileIdFromPath(path);
          if (id != null) expected[id] = path;
        }
        if (expected.length != localPathsByFileId.length) return false;
        for (final entry in expected.entries) {
          if (localPathsByFileId[entry.key] != entry.value) return false;
        }
        return true;
      }(),
      'localPathsByFileId must stay the {fileId: path} projection of '
      'exportedPaths; rebuild them together via _registerExportedPaths / '
      '_replaceExportedPaths.',
    );
  }

  Duration? localDurationForPath(String path) {
    // `.opus.bin` is ciphertext. Returning null avoids both a false frame-count
    // duration and a retry on every rebuild (null is never cached).
    if (ExportCatalog.isEncryptedRawPath(path)) return null;
    final cached = _localDurations[path];
    if (cached != null) return cached;
    if (_durationLoads.add(path)) unawaited(_loadLocalDuration(path));
    return null;
  }

  Future<void> _loadLocalDuration(String path) async {
    try {
      final value = await AudioDuration.read(path);
      if (value != null && exportedPaths.contains(path)) {
        _localDurations[path] = value;
        notifyListeners();
      }
    } finally {
      _durationLoads.remove(path);
    }
  }

  /// Test seam for an explicit WAV conversion.
  ///
  /// Production starts automatic conversions only from finalize, pull and
  /// WiFi export while [autoGenerateWav] is on; the explicit "导出为 WAV"
  /// action calls the same primitive through [exportLocalAsWav]. Tests use
  /// this seam to keep a conversion in flight (and therefore
  /// `_wavConversions` populated) while exercising explicit delete/rename.
  /// [register] and [background] mirror the caller's policy so a test can
  /// reproduce a token-less pull/Wi-Fi conversion, or the removed catalogue
  /// pre-generation, without depending on an implicit scan-time trigger.
  @visibleForTesting
  Future<String> debugConvertExportToWav(
    String path, {
    int? takeToken,
    bool register = false,
    bool background = false,
  }) => _convertExportToWav(
    path,
    register: register,
    background: background,
    takeToken: takeToken,
  );

  /// Automatic `.opus → .wav` generation for a finished recording.
  ///
  /// All production finalize/pull/Wi-Fi call sites go through this policy
  /// gate: with [autoGenerateWav] off the raw `.opus` is returned unchanged
  /// and no derivative is created. The explicit "导出为 WAV" action calls
  /// [_convertExportToWav] directly, so it is never gated by this flag.
  Future<String> _autoConvertExportToWav(
    String path, {
    bool register = true,
    bool background = false,
    List<String>? conversionFailures,
    int? takeToken,
  }) async {
    if (!autoGenerateWav) return path;
    return _convertExportToWav(
      path,
      register: register,
      background: background,
      conversionFailures: conversionFailures,
      takeToken: takeToken,
    );
  }

  /// Converts a raw `.opus` export to a playable WAV.
  ///
  /// [takeToken] tags a live final's conversion with the take that owns the
  /// bytes. It is deliberately optional: offline pulls carry no identity and
  /// keep their historical behaviour. Both the token and the source file id's
  /// fresh-open epoch (see
  /// [RealtimeBleStream.freshOpenEpochForFile]) are captured before any await
  /// and re-checked after the last one, so a WAV made from a previous take's
  /// bytes is quarantined instead of registered — it can never become the reused
  /// id's local copy or beat its `.opus` in the catalogue. The old bytes are
  /// kept: quarantine renames, it never deletes.
  Future<String> _convertExportToWav(
    String path, {
    bool register = true,
    bool background = false,
    List<String>? conversionFailures,
    int? takeToken,
  }) async {
    if (!path.endsWith('.opus')) return path;
    final id = ExportCatalog.fileIdFromPath(path);
    final wavPath = '${path.substring(0, path.length - '.opus'.length)}.wav';
    final startEpoch = id == null ? 0 : _realtime.freshOpenEpochForFile(id);
    // Re-read live state, never a cached copy: the epoch lives in the stream
    // and the owner may have been replaced by a newer take.
    bool stillCurrent() {
      if (id == null) return true;
      if (_realtime.freshOpenEpochForFile(id) != startEpoch) return false;
      if (takeToken == null) return true;
      return !(_realtime.hasTakeTokenForFile(id) &&
          _realtime.takeTokenForFile(id) != takeToken);
    }

    if (takeToken != null) {
      final owner = id == null ? null : _realtime.takeTokenForFile(id);
      if (owner != null && owner != takeToken) {
        debugPrint(
          '[Exports] skip stale WAV conversion for ${p.basename(path)}: '
          'file id now belongs to another take',
        );
        return path;
      }
    }
    await _settleStaleConversion(path, startEpoch, takeToken);
    final existing = _wavConversions[path];
    final ownsConversion = existing == null;
    if (ownsConversion &&
        startEpoch > 0 &&
        _wavArtifactEpochs[wavPath] != startEpoch &&
        await File(wavPath).exists()) {
      // A `<id>.wav` this epoch did not produce belongs to the previous take
      // (or to an older process). Move it out of the way before the converter
      // deletes/renames over the path. A shared conversion is never quarantined
      // this way: its own output may have just been renamed into place.
      await _quarantineStaleExport(wavPath);
    }
    final conversion =
        existing ?? _WavConversion(_wavConverter(path), startEpoch, takeToken);
    if (ownsConversion) {
      _wavConversions[path] = conversion;
    }
    try {
      final producedPath = await conversion.future;
      if (!stillCurrent()) {
        // The file id was reused while this conversion ran: the WAV describes
        // the previous take's bytes. Keep it out of the live catalogue
        // (quarantine, never delete the only derived copy).
        await _quarantineStaleExport(producedPath);
        return path;
      }
      if (register) {
        _registerExportedPaths([producedPath]);
        if (errorMessage == '无法准备播放，录音已保留，请重试') {
          errorMessage = null;
        }
        notifyListeners();
      }
      // The file exists even when the caller registers it itself.
      _wavArtifactEpochs[producedPath] = startEpoch;
      _failedBackgroundWavConversions.remove(path);
      return producedPath;
    } catch (error) {
      // The exception is diagnosis, not user copy. Persist it through
      // [logAppError] (release builds append to the shared app/helper log) and
      // keep every caller-facing field to a file name plus a fixed reason and
      // one action: `StateError`, `Bad state`, stack traces and directories
      // must never reach errorMessage / exportProgress.error.
      logAppError('WAV 转码失败 $path', error);
      final failure = p.basename(path);
      if (background) {
        // No production caller uses this branch after catalogue pre-generation
        // was removed. If one returns, a background conversion must not turn a
        // corrupt file into a repeating user-visible error or overwrite an
        // unrelated message; remember the exact bytes so a retry can skip
        // them. The raw exception is already in the log.
        _rememberFailedBackgroundWavConversion(path);
      }
      if (conversionFailures != null) {
        conversionFailures.add(failure);
      } else if (!background) {
        errorMessage = '无法准备播放，录音已保留，请重试';
        notifyListeners();
      }
      return path;
    } finally {
      if (ownsConversion) {
        if (identical(_wavConversions[path], conversion)) {
          _wavConversions.remove(path);
        }
        // Only the creator settles the waiters: a caller that shared this
        // conversion must not complete it a second time.
        conversion.settle();
      }
    }
  }

  /// Serialises a conversion behind one that ran for different bytes.
  ///
  /// A matching epoch *and* token is the same take continuing (pause/resume):
  /// its conversion is shared, not restarted. Anything else waits for the
  /// previous conversion to settle — its post-check, quarantine and
  /// registration have all finished — so this one cannot read, delete or
  /// rename over a path that writer still owns.
  Future<void> _settleStaleConversion(
    String path,
    int startEpoch,
    int? takeToken,
  ) async {
    final running = _wavConversions[path];
    if (running == null) return;
    if (running.epoch == startEpoch && running.token == takeToken) return;
    await running.settled.future;
  }

  /// Whether [path] can back a "已下载"/complete entry.
  ///
  /// Deliberately only `exists && length > 0`: a conversion failure still
  /// returns a usable raw `.opus` (registered and playable via the Opus muxer),
  /// so it must not be treated as "not downloaded". Only a file that vanished
  /// (deleted while a pull was still writing) is unusable.
  Future<bool> _isUsableLocalExport(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      return await file.length() > 0;
    } catch (_) {
      return false;
    }
  }

  /// Deletes device-side files left by live microphone sessions. Runs after the
  /// realtime stream finalizes, or on the next connection if the device was
  /// already gone. The Mac-local export is intentionally kept.
  Future<void> _flushPendingDeviceDeletes() async {
    if (!autoDeleteDeviceRecordings ||
        _pendingDeviceDeletes.isEmpty ||
        !_ble.isConnected) {
      return;
    }
    if (_deviceDeleteFlushRunning) {
      // A candidate enqueued (or unblocked by a list) while the running flush
      // iterates its snapshot must get its own pass; the running flush cannot
      // see it. The running flush re-schedules exactly once when it ends.
      _deviceDeleteDirty = true;
      return;
    }
    _deviceDeleteFlushRunning = true;
    final settled = Completer<void>();
    _deviceDeleteFlushSettled = settled;
    try {
      // Serialise with manual deletes: a delete ACK carries no fileId, so two
      // writers must never share the wire. The auto-delete decision/order and
      // retry ladder below are unchanged; this only delays them.
      await _withDeviceDeleteLock(_flushPendingDeviceDeletesLocked);
    } finally {
      _deviceDeleteFlushRunning = false;
      if (identical(_deviceDeleteFlushSettled, settled)) {
        _deviceDeleteFlushSettled = null;
      }
      if (!settled.isCompleted) settled.complete();
      if (_deviceDeleteDirty && !_disposed) {
        _deviceDeleteDirty = false;
        _scheduleDeviceDeleteFlush();
      }
    }
  }

  Future<void> _flushPendingDeviceDeletesLocked() async {
    var retryNeeded = false;
    var changed = false;
    try {
      for (final candidate in _pendingDeviceDeletes.values.toList()) {
        if (_disposed || !autoDeleteDeviceRecordings) break;
        final id = candidate.fileId;
        // A new take may have superseded this candidate while an earlier
        // await was in flight.
        if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
        // File ids are only unique per recorder. A candidate from another
        // device must never send a delete on this link: the same id there may
        // be an unrelated take. Drop it; the local copy stays.
        if (candidate.deviceId != _currentDeviceId) {
          _pendingDeviceDeletes.remove(id);
          changed = true;
          stderr.writeln(
            '[MicMode] keep device file $id: candidate belongs to another '
            'device (${candidate.deviceId ?? "-"})',
          );
          continue;
        }
        if (!_candidateIdentityStillValid(candidate)) {
          // The journal must still name this exact finalized take/path right
          // before a delete write. A missing journal, another take's token, a
          // changed path or an unpersisted identity retires the candidate.
          _pendingDeviceDeletes.remove(id);
          changed = true;
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.kept,
            reason: DeviceDeleteReason.fileIdReused,
            localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
            deviceId: candidate.deviceId,
          );
          stderr.writeln(
            '[MicMode] keep device file $id: take identity no longer matches '
            'the journal',
          );
          continue;
        }
        // Re-measure everything right before deciding: the candidate only
        // stores verified facts, never a promise that they still hold.
        var opusExists = false;
        var opusLength = -1;
        try {
          final file = File(candidate.opusPath);
          opusExists = file.existsSync();
          if (opusExists) opusLength = file.lengthSync();
        } catch (_) {}
        final facts = DeviceDeleteFacts(
          autoDeleteEnabled: autoDeleteDeviceRecordings,
          // A candidate only exists for an App-started, App-stopped take, so
          // the ownership gates are facts of the candidate itself.
          hasAppTake: true,
          appStopRequested: true,
          takePaused: false,
          takeInterrupted: false,
          takeFileId: id,
          finalFileId: id,
          bytesReceived: candidate.bytesReceived,
          sequenceGaps: candidate.sequenceGaps,
          resumedSession: candidate.resumedSession,
          integritySuspect: candidate.integritySuspect,
          opusExists: opusExists,
          opusLength: opusLength,
          devicePayloadBytes: _devicePayloadBytesFor(id),
          // A start's drain window is as blocking as a live take: no delete
          // may be *decided* while the new take's `01` is about to go out.
          currentlyRecording:
              recording ||
              recordingPaused ||
              _takeStartInProgress ||
              _startRecordInFlight ||
              _startAckGate != null,
          realtimeActive: realtimeState.active,
          fileIdWasPreExisting: candidate.fileIdWasPreExisting,
          identityUnproven: candidate.identityUnproven,
        );
        // A delete write already went out, but the published inventory no
        // longer lists the file (the id was omitted after confirmation).
        // Confirming it through `DeviceDeletePolicy` would see a missing
        // manifest entry and hold forever. When the device is idle, resolve it
        // with one fresh non-publishing inventory generation instead: a
        // non-empty list omitting the id (or two empty lists) confirms the
        // deletion; a still-listed id resets the write state; a missing write
        // completion timestamp retires the candidate fail-closed without ever
        // claiming a deletion. Local completeness is re-verified before the
        // candidate is marked confirmed.
        if (candidate.deleteWritten &&
            facts.devicePayloadBytes == null &&
            !facts.currentlyRecording &&
            !facts.realtimeActive) {
          if (candidate.writeCompletedElapsed == null) {
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.listTimeout,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln(
              '[MicMode] retire device file $id: written delete has no '
              'write completion timestamp',
            );
            continue;
          }
          final evidence = await _confirmAutoDeleteWithList(candidate);
          if (_disposed) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          final busyNow =
              recording ||
              recordingPaused ||
              _takeStartInProgress ||
              _startRecordInFlight ||
              _startAckGate != null ||
              realtimeState.active;
          if (busyNow) {
            retryNeeded = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.pending,
              reason: DeviceDeleteReason.deviceBusy,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            continue;
          }
          if (!_candidateIdentityStillValid(candidate)) {
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.fileIdReused,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            continue;
          }
          switch (evidence) {
            case _AutoDeleteEvidence.confirmed:
              var localComplete = _factsLocalCopyConfirmed(facts);
              if (localComplete) {
                try {
                  final file = File(candidate.opusPath);
                  localComplete =
                      file.existsSync() &&
                      file.lengthSync() == candidate.bytesReceived;
                } catch (_) {
                  localComplete = false;
                }
              }
              _pendingDeviceDeletes.remove(id);
              changed = true;
              if (localComplete) {
                files.removeWhere((f) => f.fileId == id);
                selectedFileIds.remove(id);
                _recordDeviceDeleteStatus(
                  fileId: id,
                  stage: DeviceDeleteStage.deleted,
                  reason: DeviceDeleteReason.confirmed,
                  localCopyConfirmed: true,
                  deviceId: candidate.deviceId,
                  facts: facts,
                  finalizedAtElapsed: candidate.finalizedAtElapsed,
                  takeToken: candidate.takeToken,
                  exactPath: candidate.exactPath,
                );
                stderr.writeln('[MicMode] deleted device file $id (written)');
                statusMessage = '已删除设备端录音（本次）';
                notifyListeners();
              } else {
                _recordDeviceDeleteStatus(
                  fileId: id,
                  stage: DeviceDeleteStage.kept,
                  reason: DeviceDeleteReason.localIncomplete,
                  localCopyConfirmed: false,
                  deviceId: candidate.deviceId,
                  facts: facts,
                  finalizedAtElapsed: candidate.finalizedAtElapsed,
                  takeToken: candidate.takeToken,
                  exactPath: candidate.exactPath,
                );
                stderr.writeln(
                  '[MicMode] keep device file $id: local copy incomplete '
                  'after written-delete confirmation',
                );
              }
              break;
            case _AutoDeleteEvidence.present:
              candidate.deleteWritten = false;
              candidate.writeCompletedElapsed = null;
              candidate.emptyListConfirmations = 0;
              retryNeeded = true;
              changed = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.kept,
                reason: DeviceDeleteReason.stillPresent,
                localCopyConfirmed: _factsLocalCopyConfirmed(facts),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln(
                '[MicMode] device file $id still present (written): reset '
                'write state for retry',
              );
              unawaited(_requestFileList('deleteResync', coalesce: false));
              break;
            case _AutoDeleteEvidence.retryList:
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.awaitingConfirmation,
                localCopyConfirmed: _factsLocalCopyConfirmed(facts),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              _scheduleDeviceDeleteFlush();
              break;
            case _AutoDeleteEvidence.unusable:
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.pending,
                reason: DeviceDeleteReason.listTimeout,
                localCopyConfirmed: _factsLocalCopyConfirmed(facts),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
          }
          continue;
        }
        final decision = _deletePolicy.decide(facts);
        if (decision == DeleteDecision.drop) {
          _pendingDeviceDeletes.remove(id);
          changed = true;
          if (_deletePolicy.needsOfflineCompletion(facts)) {
            // The live mirror is byte-exact for everything the realtime stream
            // delivered; the device just appended its finalize tail. Fetch the
            // exact file through the background pull path, then decide again
            // with the full local copy as the candidate. This pull is also
            // allowed when automatic transfer is off: it is restricted to the
            // claimed id and exists only to finish the delete.
            _offlineDeleteClaims.putIfAbsent(
              id,
              () => _OfflineDeleteClaim(
                deviceId: candidate.deviceId,
                fileId: id,
                opusPath: candidate.opusPath,
                manifestBytes: facts.devicePayloadBytes!,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              ),
            );
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.pending,
              reason: DeviceDeleteReason.awaitingConfirmation,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln(
              '[MicMode] defer device file $id: pull finalize tail '
              '(local=$opusLength manifest=${facts.devicePayloadBytes})',
            );
            _scheduleAutoTransferMissing();
          } else {
            // Keep the device file; the candidate can never become deletable.
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: _keptReasonForFacts(facts),
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln('[MicMode] keep device file $id: policy drop');
          }
          continue;
        }
        if (decision == DeleteDecision.hold) {
          retryNeeded = true;
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.pending,
            reason: _pendingReasonForFacts(facts),
            localCopyConfirmed: _factsLocalCopyConfirmed(facts),
            deviceId: candidate.deviceId,
            facts: facts,
            finalizedAtElapsed: candidate.finalizedAtElapsed,
            takeToken: candidate.takeToken,
            exactPath: candidate.exactPath,
          );
          stderr.writeln('[MicMode] hold device file $id: retry later');
          continue;
        }
        // A bounded Opus sample probe gates the destructive write. It runs
        // once per unwritten candidate; a written delete only needs the
        // inventory confirmation below.
        if (!candidate.deleteWritten) {
          final verdict = await _probeOpusSamples(
            candidate.exactPath,
            fileId: id,
            force: candidate.forceProbe,
          );
          if (_disposed || !autoDeleteDeviceRecordings) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          if (verdict != OpusSampleVerdict.ok) {
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.localIncomplete,
              localCopyConfirmed: false,
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln(
              '[MicMode] keep device file $id: opus sample probe '
              '${verdict.name}',
            );
            continue;
          }
        }
        // The write and its evidence share one manual-delete window: the
        // ACK carries no fileId, so the generic "文件已删除" handler and its
        // follow-up list must stay suppressed until the inventory answers.
        _deviceDeleteConfirmationDepth++;
        try {
          if (!candidate.deleteWritten) {
            // Never arm the next waiter inside the previous write's ACK quiet
            // window (a late ACK is indistinguishable from this one).
            await _waitDeleteAckQuietWindow();
            if (_disposed) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            final write = await _deleteDeviceFileLocked(
              id,
              stillValid: () => identical(_pendingDeviceDeletes[id], candidate),
            );
            if (write == null) {
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.pending,
                reason: DeviceDeleteReason.disconnected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            final ack = await write.ack;
            if (_disposed) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            if (ack.status == _DeleteAckStatus.rejected) {
              // Explicit refusal: the file stays and this candidate retries.
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.kept,
                reason: DeviceDeleteReason.ackRejected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln('[MicMode] delete device file $id rejected');
              continue;
            }
            if (ack.status == _DeleteAckStatus.aborted) {
              // The link went away. Reconnect re-arms the flush; the ladder
              // must not be spent while nothing can be tried.
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.disconnected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            // A completed write (even with an ACK timeout) is still not a
            // deletion: only the following inventory may confirm it.
            candidate.deleteWritten = true;
            candidate.writeCompletedElapsed = write.writeCompletedElapsed;
            candidate.emptyListConfirmations = 0;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.unknown,
              reason: DeviceDeleteReason.awaitingConfirmation,
              localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
          }
          final evidence = await _confirmAutoDeleteWithList(candidate);
          if (_disposed) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          switch (evidence) {
            case _AutoDeleteEvidence.confirmed:
              // The only place an auto delete removes the candidate and row.
              _pendingDeviceDeletes.remove(id);
              files.removeWhere((f) => f.fileId == id);
              selectedFileIds.remove(id);
              changed = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.deleted,
                reason: DeviceDeleteReason.confirmed,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln('[MicMode] deleted device file $id');
              statusMessage = '已删除设备端录音（本次）';
              notifyListeners();
              break;
            case _AutoDeleteEvidence.present:
              // The device still lists the file: write again on the retry.
              candidate.deleteWritten = false;
              candidate.emptyListConfirmations = 0;
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.kept,
                reason: DeviceDeleteReason.stillPresent,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln(
                '[MicMode] device file $id still present: retry later',
              );
              break;
            case _AutoDeleteEvidence.retryList:
              // One complete empty inventory is weaker evidence than a
              // non-empty list omitting the id; require a second generation.
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.awaitingConfirmation,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              _scheduleDeviceDeleteFlush();
              break;
            case _AutoDeleteEvidence.unusable:
              candidate.deleteWritten = false;
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.pending,
                reason: DeviceDeleteReason.listTimeout,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
          }
        } finally {
          if (_deviceDeleteConfirmationDepth > 0) {
            _deviceDeleteConfirmationDepth--;
          }
          if (_deviceDeleteConfirmationDepth == 0) {
            _deviceDeleteAckWaiter = null;
            _deviceDeleteAckArmedElapsed = null;
          }
        }
      }
      if (changed) await _persistSettings();
      if (_pendingDeviceDeletes.isEmpty) {
        _deviceDeleteRetryAttempts = 0;
        _deviceDeleteRetryTimer?.cancel();
        _deviceDeleteRetryTimer = null;
      } else if (!_disposed && retryNeeded) {
        _scheduleDeviceDeleteRetry();
      }
    } finally {
      // The caller owns `_deviceDeleteFlushRunning`.
    }
  }

  /// One non-publishing inventory generation after an auto-delete write.
  ///
  /// A non-empty list omitting the id is immediate evidence; an empty list is
  /// only trusted twice (a device that is still committing/rebooting can
  /// return an empty page that proves nothing). Returns [_AutoDeleteEvidence]
  /// so the caller never treats "not yet provable" as a deletion.
  Future<_AutoDeleteEvidence> _confirmAutoDeleteWithList(
    _DeleteCandidate candidate,
  ) async {
    final wroteAt = candidate.writeCompletedElapsed;
    if (wroteAt == null) return _AutoDeleteEvidence.unusable;
    final snapshot = await _startFileListRun(
      'deleteConfirmAuto',
      coalesce: false,
      after: wroteAt,
      bypassBusyGuard: true,
    );
    if (_disposed ||
        !identical(_pendingDeviceDeletes[candidate.fileId], candidate)) {
      return _AutoDeleteEvidence.unusable;
    }
    if (!connected ||
        !_ble.isConnected ||
        snapshot.result != _FileListResult.complete ||
        snapshot.suspect ||
        snapshot.startedAtElapsed <= wroteAt ||
        // Superseded while we waited: this snapshot describes an older
        // inventory and cannot prove anything about this id.
        snapshot.generation != _fileListGeneration) {
      return _AutoDeleteEvidence.unusable;
    }
    if (snapshot.files.isEmpty) {
      candidate.emptyListConfirmations++;
      if (candidate.emptyListConfirmations >= 2) {
        return _AutoDeleteEvidence.confirmed;
      }
      return _AutoDeleteEvidence.retryList;
    }
    candidate.emptyListConfirmations = 0;
    return snapshot.files.any((f) => f.fileId == candidate.fileId)
        ? _AutoDeleteEvidence.present
        : _AutoDeleteEvidence.confirmed;
  }

  /// Settle timer between a realtime `done` final and the first delete flush.
  void _scheduleDeviceDeleteFlush() {
    if (_disposed) return;
    // Every trigger that can re-arm the flush restarts the hold ladder: the
    // candidate may have burned all retries while its blocking fact was still
    // true (live take, missing manifest, disconnected link).
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteRetryAttempts = 0;
    if (_deviceDeleteFlushRunning) {
      _deviceDeleteDirty = true;
      return;
    }
    _deviceDeleteFlushTimer?.cancel();
    _deviceDeleteFlushTimer = Timer(deviceDeleteFlushDelay, () {
      _deviceDeleteFlushTimer = null;
      unawaited(_flushPendingDeviceDeletes());
    });
  }

  void _scheduleDeviceDeleteRetry() {
    if (_disposed) return;
    if (_deviceDeleteRetryAttempts >= deviceDeleteRetryDelays.length) return;
    if (_deviceDeleteRetryTimer?.isActive ?? false) return;
    final delay = deviceDeleteRetryDelays[_deviceDeleteRetryAttempts];
    _deviceDeleteRetryAttempts++;
    _deviceDeleteRetryTimer = Timer(delay, () {
      _deviceDeleteRetryTimer = null;
      if (!connected || !_ble.isConnected) {
        // The armed attempt could not run; refund it instead of consuming the
        // ladder while a link is gone. Reconnect re-arms the flush.
        if (_deviceDeleteRetryAttempts > 0) _deviceDeleteRetryAttempts--;
        return;
      }
      unawaited(_flushPendingDeviceDeletes());
    });
  }

  /// Serialises every device-delete write (auto flush + manual). A delete ACK
  /// has no fileId, so concurrent writers make it impossible to attribute.
  Future<T> _withDeviceDeleteLock<T>(Future<T> Function() action) {
    final previous = _deviceDeleteLock;
    final gate = Completer<void>();
    _deviceDeleteLock = gate.future;
    return previous.then((_) => action()).whenComplete(() {
      if (!gate.isCompleted) gate.complete();
    });
  }

  /// Quiet window since the last delete write/ACK. Runs before the waiter is
  /// armed so a late ACK from the previous write is dropped, while this
  /// delete's own (post-write) ACK is still accepted.
  Future<void> _waitDeleteAckQuietWindow() async {
    var last = _lastDeleteWriteElapsed;
    final lastAck = _lastDeleteAckElapsed;
    if (lastAck != null && (last == null || lastAck > last)) last = lastAck;
    if (last == null) return;
    final remaining =
        deviceDeleteAckQuietWindow - (_deleteClock.elapsed - last);
    if (remaining > Duration.zero) {
      await Future<void>.delayed(remaining);
    }
  }

  /// Sends one `1A/10` under an already-held delete lock and returns the ACK
  /// future plus the write completion time. Callers must never wrap this in
  /// [_withDeviceDeleteLock] again (the batch holds the lock once).
  ///
  /// The write is tombstoned by the arbiter when a start's drain window opened
  /// before it reached the wire (or a take began meanwhile), so a delete
  /// enqueued before `0x18/82 01` can never be written after it. The drain
  /// itself passes [allowDuringTakeStart] because it is the lock-holding owner
  /// of that window and must write before `01`.
  Future<_DeleteWriteResult?> _deleteDeviceFileLocked(
    int fileId, {
    bool allowDuringTakeStart = false,
    bool Function()? stillValid,
  }) async {
    final waiter = Completer<_DeleteAck>();
    _deviceDeleteAckWaiter = waiter;
    _deviceDeleteAckArmedElapsed = _deleteClock.elapsed;
    try {
      await _writeWire(
        DeviceCommands.deleteFile(fileId),
        stillValid: () =>
            (allowDuringTakeStart ||
                (!_takeStartInProgress &&
                    !_startRecordInFlight &&
                    _startAckGate == null &&
                    !recording &&
                    !recordingPaused)) &&
            (stillValid?.call() ?? true),
      );
    } catch (error) {
      stderr.writeln('[Delete] write $fileId failed: $error');
      if (identical(_deviceDeleteAckWaiter, waiter)) {
        _deviceDeleteAckWaiter = null;
        _deviceDeleteAckArmedElapsed = null;
      }
      if (!waiter.isCompleted) waiter.complete(_DeleteAck.aborted);
      return null;
    }
    final completedAt = _deleteClock.elapsed;
    _lastDeleteWriteElapsed = completedAt;
    return _DeleteWriteResult(
      ack: waiter.future.timeout(
        _deleteAckTimeout,
        onTimeout: () => _DeleteAck.timeout,
      ),
      writeCompletedElapsed: completedAt,
    );
  }

  DeviceDeleteOutcome _deleteFailure(
    int fileId,
    DeviceDeleteFailure failure, {
    String? status,
    String? error,
  }) {
    if (status != null) statusMessage = status;
    if (error != null) errorMessage = error;
    notifyListeners();
    return DeviceDeleteOutcome(
      fileId: fileId,
      deleted: false,
      failure: failure,
    );
  }

  bool isDeletingDeviceFile(int fileId) =>
      deletingDeviceFileIds.contains(fileId);

  /// Whether [fileId] may be deleted right now.
  ///
  /// Covers the per-row and device-take guards only: an unbound paused take,
  /// the row's own deletion lock, and a bound take that is still audio-locked.
  /// Global busy/connection guards (auto transfer, BLE download, export,
  /// connection) are not covered. The Files UI's shared `busy` check closes
  /// the batch entry points for the transfer/download/export windows, and
  /// [deleteDeviceFileConfirmed] re-checks every guard on the wire path.
  bool canDeleteDeviceFile(int fileId) {
    if (deviceTakeMayBeOpen ||
        _hasUnboundPausedTake ||
        deletingDeviceFileIds.contains(fileId) ||
        _isRecordingAudioLocked(fileId, localPathFor(fileId))) {
      return false;
    }
    return true;
  }

  /// Deletes one device file only after the device ACK'd `1A/10` or a fresh
  /// list omits it. Never removes the row optimistically.
  Future<DeviceDeleteOutcome> deleteDeviceFileConfirmed(int fileId) async {
    // S0: synchronous idempotency/locking. `deletingDeviceFileIds.add` happens
    // before the first await, so a repeated tap while the lock is queued is
    // rejected as `busy` instead of arming a second ACK waiter.
    if (deletingDeviceFileIds.contains(fileId)) {
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.busy,
      );
    }
    // The auto transfer briefly marks itself active before `phase` turns busy.
    // A delete must not share the link/puller with that early window.
    if (_autoTransferRunning) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.busy,
        error: '正在自动传输，请稍后再试',
      );
    }
    // Same early window for the serial batch: it owns the link for the whole
    // run, not only for its current id (`fileId == downloadingFileId` below
    // cannot cover the preparation or the other ids).
    if (_bleBatchDownloadRunning) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.busy,
        error: '正在批量下载，请稍后再试',
      );
    }
    // The unknown take may be this very row (or any row): no id is safe to
    // delete until a probe/stop resolves the device state.
    if (deviceTakeMayBeOpen) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.locked,
        error: '录音状态待确认，请先结束录音',
      );
    }
    if (_hasUnboundPausedTake ||
        _isRecordingAudioLocked(fileId, localPathFor(fileId)) ||
        fileId == downloadingFileId ||
        fileId == _autoDownloadingFileId ||
        isExporting) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.locked,
        error: '录音保存后再删除',
      );
    }
    if (!connected || !_ble.isConnected) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.notConnected,
        error: '未连接',
      );
    }

    deletingDeviceFileIds.add(fileId);
    _deviceDeleteConfirmationDepth++;
    phase = AppPhase.busy;
    statusMessage = '正在删除文件…';
    errorMessage = null;
    notifyListeners();

    var outcome = DeviceDeleteOutcome(
      fileId: fileId,
      deleted: false,
      failure: DeviceDeleteFailure.disconnected,
    );
    try {
      outcome = await _withDeviceDeleteLock(
        () => _confirmDeviceDeleteLocked(fileId),
      );
    } finally {
      deletingDeviceFileIds.remove(fileId);
      if (_deviceDeleteConfirmationDepth > 0) {
        _deviceDeleteConfirmationDepth--;
      }
      if (_deviceDeleteConfirmationDepth == 0) {
        _deviceDeleteAckWaiter = null;
        _deviceDeleteAckArmedElapsed = null;
        _releaseBusyIfIdle();
      }
      if (_pendingDeviceDeletes.isNotEmpty) {
        _scheduleDeviceDeleteFlush();
      }
      notifyListeners();
    }
    return outcome;
  }

  Future<DeviceDeleteOutcome> _confirmDeviceDeleteLocked(int fileId) async {
    // S1: a concurrent exit may have released this id while we queued.
    if (!deletingDeviceFileIds.contains(fileId)) {
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.busy,
      );
    }
    if (!connected || !_ble.isConnected) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.notConnected,
        error: '未连接',
      );
    }

    // S2: drain a previous write's late ACK before arming.
    await _waitDeleteAckQuietWindow();
    if (!connected || !_ble.isConnected) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.notConnected,
        error: '未连接',
      );
    }

    // S3/S4: arm, write, wait up to 1500 ms.
    final write = await _deleteDeviceFileLocked(fileId);
    if (write == null) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.disconnected,
        status: '删除未确认',
        error: '删除结果未确认，请重连后刷新',
      );
    }
    final ack = await write.ack;
    if (ack.status == _DeleteAckStatus.rejected) {
      // S8: no list query on an explicit refusal; the file stays.
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.ackRejected,
        status: '删除失败',
        error: '设备拒绝了删除请求',
      );
    }
    if (ack.status == _DeleteAckStatus.aborted) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.disconnected,
        status: '删除未确认',
        error: '删除结果未确认，请重连后刷新',
      );
    }

    // S6: one fresh, non-publishing list generation. The hard freshness rule
    // is the run start time, not a debug assert.
    final snapshot = await _startFileListRun(
      'deleteConfirm',
      coalesce: false,
      after: write.writeCompletedElapsed,
      bypassBusyGuard: true,
    );
    if (!connected ||
        !_ble.isConnected ||
        snapshot.result != _FileListResult.complete ||
        snapshot.suspect ||
        snapshot.startedAtElapsed <= write.writeCompletedElapsed ||
        // Superseded while we waited: that snapshot describes an older
        // inventory, so it cannot prove this id is gone.
        snapshot.generation != _fileListGeneration) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.disconnected,
        status: '删除未确认',
        error: '删除结果未确认，请重连后刷新',
      );
    }
    if (snapshot.files.any((f) => f.fileId == fileId)) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.notConfirmed,
        status: '删除结果未确认',
        error: '删除结果未确认，请重试',
      );
    }

    // S7: the only place a confirmed manual delete removes the row.
    files.removeWhere((f) => f.fileId == fileId);
    selectedFileIds.remove(fileId);
    _pendingDeviceDeletes.remove(fileId);
    // N1: the device file is gone, so a claim for the same id can never be
    // satisfied and would only leak (re-arm claim-only pulls and block WAV
    // cleanup forever). Priority is explicit: a manual confirmed delete beats
    // an automatic claim, which beats a pending auto candidate. Read the old
    // local-copy verdict first, then revoke *only* this id's claim; never write
    // a `kept` status (that would overwrite the `deleted/confirmed` decision
    // recorded below). This runs inside `_withDeviceDeleteLock`, the same lock
    // that creates claims.
    final localCopyConfirmed = _storedLocalCopyConfirmed(fileId);
    if (_offlineDeleteClaims.remove(fileId) != null) {
      stderr.writeln(
        '[MicMode] revoke claim for $fileId: device file deleted manually',
      );
    }
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.deleted,
      reason: DeviceDeleteReason.confirmed,
      localCopyConfirmed: localCopyConfirmed,
    );
    await _persistSettings();
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
    statusMessage = '文件已删除';
    errorMessage = null;
    notifyListeners();
    return DeviceDeleteOutcome(fileId: fileId, deleted: true);
  }

  /// Deletes every selected, unlocked file.
  Future<DeviceDeleteBatchOutcome> deleteSelectedDeviceFilesConfirmed() =>
      deleteDeviceFilesConfirmed(selectedFileIds.toList(growable: false));

  /// Deletes [fileIds], then confirms all writes with a single fresh list.
  /// Only ids absent from that list are removed.
  ///
  /// Taking explicit ids lets the Files retry action act on a failure snapshot
  /// instead of sweeping in rows the user selected after the failure.
  Future<DeviceDeleteBatchOutcome> deleteDeviceFilesConfirmed(
    Iterable<int> fileIds,
  ) async {
    final selectedIds = fileIds.toSet().toList()..sort();
    // The auto transfer briefly marks itself active before `phase` turns busy.
    // No batch write may share the link/puller with that window.
    if (selectedIds.isNotEmpty && _autoTransferRunning) {
      statusMessage = '正在自动传输，请稍后再试';
      errorMessage = '正在自动传输，请稍后再试';
      notifyListeners();
      return DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: selectedIds,
        results: <DeviceDeleteOutcome>[
          for (final id in selectedIds)
            DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.busy,
            ),
        ],
      );
    }
    // The BLE batch download reserves the link synchronously and only sets
    // `downloadingFileId` per item, so the checks below cannot see it. Close
    // the whole delete path for the batch's lifetime.
    if (selectedIds.isNotEmpty && _bleBatchDownloadRunning) {
      statusMessage = '正在批量下载，请稍后再试';
      errorMessage = '正在批量下载，请稍后再试';
      notifyListeners();
      return DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: selectedIds,
        results: <DeviceDeleteOutcome>[
          for (final id in selectedIds)
            DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.busy,
            ),
        ],
      );
    }
    // D14: every device batch write is closed while a local take is recording,
    // paused, finalizing, or streaming. The per-row `lockedIds` check below
    // cannot see an in-flight take that has not published its file id yet, and
    // the batch also owns the BLE link while the take is still open. Refuse
    // the whole batch before touching the wire; single-row delete keeps its
    // existing per-row guard.
    if (selectedIds.isNotEmpty && _liveProcessing) {
      statusMessage = '暂时无法删除';
      errorMessage = '录音保存后再删除';
      notifyListeners();
      return DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: selectedIds,
        results: <DeviceDeleteOutcome>[
          for (final id in selectedIds)
            DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.locked,
            ),
        ],
      );
    }
    // A paused take is still open on the device: it is reported as `locked`
    // instead of being silently dropped from the batch. An unbound pause
    // cannot be matched to an id, so it locks every selected row.
    final lockedIds = selectedIds
        .where(
          (id) =>
              deviceTakeMayBeOpen ||
              _hasUnboundPausedTake ||
              _isRecordingAudioLocked(id, localPathFor(id)),
        )
        .toList(growable: false);
    final ids = selectedIds
        .where(
          (id) =>
              !lockedIds.contains(id) && !deletingDeviceFileIds.contains(id),
        )
        .toList(growable: false);
    if (ids.isEmpty && lockedIds.isEmpty) {
      return const DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: <int>[],
        results: <DeviceDeleteOutcome>[],
      );
    }
    if (ids.isEmpty && lockedIds.isNotEmpty) {
      // Nothing may be written while every selected take is still open; the
      // batch must never turn into a "0 个未确认" busy spinner.
      statusMessage = '暂时无法删除';
      errorMessage = '录音保存后再删除';
      notifyListeners();
      return DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: lockedIds,
        results: <DeviceDeleteOutcome>[
          for (final id in lockedIds)
            DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.locked,
            ),
        ],
      );
    }
    if (!connected || !_ble.isConnected) {
      errorMessage = lockedIds.isEmpty ? '未连接' : '未连接；录音保存后再删除';
      notifyListeners();
      final results = <DeviceDeleteOutcome>[
        for (final id in ids)
          DeviceDeleteOutcome(
            fileId: id,
            deleted: false,
            failure: DeviceDeleteFailure.notConnected,
          ),
        for (final id in lockedIds)
          DeviceDeleteOutcome(
            fileId: id,
            deleted: false,
            failure: DeviceDeleteFailure.locked,
          ),
      ];
      return DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: <int>[...ids, ...lockedIds]..sort(),
        results: results,
      );
    }

    // Claim every id before the first await so per-row spinners disable
    // and repeated taps are rejected.
    for (final id in ids) {
      deletingDeviceFileIds.add(id);
    }
    _deviceDeleteConfirmationDepth++;
    phase = AppPhase.busy;
    errorMessage = null;
    statusMessage = '正在删除 1/${ids.length}…';
    notifyListeners();

    // Locked ids never reach the wire; they keep their `locked` result so the
    // batch stays a partial success instead of dropping them silently.
    final outcomes = <int, DeviceDeleteOutcome>{
      for (final id in lockedIds)
        id: DeviceDeleteOutcome(
          fileId: id,
          deleted: false,
          failure: DeviceDeleteFailure.locked,
        ),
    };
    final awaitingList = <int>[];
    Duration? lastWrite;
    try {
      await _withDeviceDeleteLock(() async {
        if (!connected || !_ble.isConnected) {
          for (final id in ids) {
            outcomes[id] = DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.notConnected,
            );
          }
          return;
        }
        // One quiet window for the whole batch.
        await _waitDeleteAckQuietWindow();
        for (var i = 0; i < ids.length; i++) {
          final id = ids[i];
          if (!connected || !_ble.isConnected) break;
          if (!deletingDeviceFileIds.contains(id)) {
            outcomes[id] = DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.busy,
            );
            continue;
          }
          statusMessage = '正在删除 ${i + 1}/${ids.length}…';
          notifyListeners();
          final write = await _deleteDeviceFileLocked(id);
          if (write == null) break;
          lastWrite = write.writeCompletedElapsed;
          final ack = await write.ack;
          if (ack.status == _DeleteAckStatus.rejected) {
            // Remember the refusal, but still let the final list decide: a
            // late rejection from the previous item can complete this waiter
            // (the ACK carries no fileId), and skipping the list would leave
            // a row whose file the device did delete. The list is the
            // authority for every written id (spec §一 batch flow).
            outcomes[id] = DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.ackRejected,
            );
            awaitingList.add(id);
          } else if (ack.status == _DeleteAckStatus.aborted) {
            outcomes[id] = DeviceDeleteOutcome(
              fileId: id,
              deleted: false,
              failure: DeviceDeleteFailure.disconnected,
            );
            break;
          } else {
            // ACK ok, or no ACK: the list is the final authority.
            awaitingList.add(id);
          }
          if (i + 1 < ids.length) {
            // Never arm the next waiter inside the previous write's ACK quiet
            // window; a 150 ms beat is shorter than
            // deviceDeleteAckQuietWindow by default.
            await _waitDeleteAckQuietWindow();
          }
        }
      });

      // Keep phase busy through the confirmation list too. The request
      // bypasses the busy guard, and letting the UI out of busy here would
      // re-enable download/selection while the rows still show "deleting".
      _FileListSnapshot? snapshot;
      if (awaitingList.isNotEmpty && connected && _ble.isConnected) {
        snapshot = await _startFileListRun(
          'deleteConfirm',
          coalesce: false,
          after: lastWrite,
          bypassBusyGuard: true,
        );
      }
      final usableSnapshot = snapshot;
      final usable =
          usableSnapshot != null &&
          usableSnapshot.result == _FileListResult.complete &&
          !usableSnapshot.suspect &&
          lastWrite != null &&
          usableSnapshot.startedAtElapsed > lastWrite! &&
          // A newer generation since this snapshot means the inventory moved
          // on; the old list is no longer evidence about the deleted id.
          usableSnapshot.generation == _fileListGeneration;
      final snapshotFiles = usable
          ? usableSnapshot.files
          : const <OfflineFileEntry>[];
      for (final id in awaitingList) {
        final existing = outcomes[id];
        if (!usable) {
          outcomes[id] =
              existing ??
              DeviceDeleteOutcome(
                fileId: id,
                deleted: false,
                failure: DeviceDeleteFailure.disconnected,
              );
        } else if (snapshotFiles.any((f) => f.fileId == id)) {
          outcomes[id] =
              existing ??
              DeviceDeleteOutcome(
                fileId: id,
                deleted: false,
                failure: DeviceDeleteFailure.notConfirmed,
              );
        } else {
          outcomes[id] = DeviceDeleteOutcome(fileId: id, deleted: true);
        }
      }
      for (final id in ids) {
        outcomes.putIfAbsent(
          id,
          () => DeviceDeleteOutcome(
            fileId: id,
            deleted: false,
            failure: DeviceDeleteFailure.disconnected,
          ),
        );
      }

      // Apply only confirmed removals, persist once, keep failed rows.
      final deletedIds = ids
          .where((id) => outcomes[id]!.deleted)
          .toList(growable: false);
      if (deletedIds.isNotEmpty) {
        files.removeWhere((f) => deletedIds.contains(f.fileId));
        // N1: revoke claims for the ids the fresh list proved gone, and only
        // those. The write lock was released between batch steps, so take it
        // once more here: claim creation always runs under this lock, and a
        // confirmed manual delete must win over a stale claim (which would
        // otherwise re-arm claim-only pulls and block WAV cleanup forever).
        // A failed/unconfirmed/ACK-rejected id keeps its claim untouched, and
        // an unrelated id is never swept.
        await _withDeviceDeleteLock(() async {
          for (final id in deletedIds) {
            if (_offlineDeleteClaims.remove(id) != null) {
              stderr.writeln(
                '[MicMode] revoke claim for $id: device file deleted '
                'manually',
              );
            }
          }
        });
        for (final id in deletedIds) {
          final localCopyConfirmed = _storedLocalCopyConfirmed(id);
          selectedFileIds.remove(id);
          _pendingDeviceDeletes.remove(id);
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.deleted,
            reason: DeviceDeleteReason.confirmed,
            localCopyConfirmed: localCopyConfirmed,
            notify: false,
          );
        }
        await _persistSettings();
        if (_pendingDeviceDeletes.isEmpty) {
          _deviceDeleteRetryAttempts = 0;
          _deviceDeleteRetryTimer?.cancel();
          _deviceDeleteRetryTimer = null;
        }
      }
      // P0-3: only confirmed deletions leave the selection. Failed/locked ids
      // stay selected (and the toolbar stays open) so the user can retry them;
      // exit selection only when nothing is left to act on.
      selectedFileIds.removeAll(deletedIds);
      selecting = selectedFileIds.isNotEmpty;
      final failedIds = <int>[
        ...lockedIds,
        ...ids.where((id) => !outcomes[id]!.deleted),
      ]..sort();
      statusMessage = deletedIds.isNotEmpty
          ? '已删除 ${deletedIds.length} 个设备端录音'
          : '删除结果未确认';
      errorMessage = lockedIds.isNotEmpty
          ? '录音保存后再删除'
          : (failedIds.isNotEmpty
                ? '${failedIds.length} 个录音未确认删除，请刷新后重试'
                : null);
      notifyListeners();
      return DeviceDeleteBatchOutcome(
        deleted: deletedIds.length,
        failed: failedIds,
        results: <DeviceDeleteOutcome>[
          for (final id in [...ids, ...lockedIds]) outcomes[id]!,
        ],
      );
    } finally {
      for (final id in ids) {
        deletingDeviceFileIds.remove(id);
      }
      if (_deviceDeleteConfirmationDepth > 0) {
        _deviceDeleteConfirmationDepth--;
      }
      if (_deviceDeleteConfirmationDepth == 0) {
        _deviceDeleteAckWaiter = null;
        _deviceDeleteAckArmedElapsed = null;
        _releaseBusyIfIdle();
      }
      if (_pendingDeviceDeletes.isNotEmpty) {
        _scheduleDeviceDeleteFlush();
      }
      notifyListeners();
    }
  }

  Future<bool> deleteFile(int fileId) async =>
      (await deleteDeviceFileConfirmed(fileId)).deleted;

  Future<int> deleteSelectedDeviceFiles() async =>
      (await deleteSelectedDeviceFilesConfirmed()).deleted;

  /// Retries queued auto-delete candidates (used by the storage card's
  /// "重试" action). Does not alter the R1a policy; it does restart the hold
  /// ladder, which may already be exhausted from automatic retries.
  Future<void> retryPendingDeviceDeletes() async {
    if (!connected || !_ble.isConnected) return;
    if (!autoDeleteDeviceRecordings || _pendingDeviceDeletes.isEmpty) return;
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteRetryAttempts = 0;
    _deviceDeleteDirty = false;
    await _flushPendingDeviceDeletes();
  }

  /// Last bind/unbind we sent: true=bind, false=unbind, null=unknown.
  /// Feishu uses the same RX id (0x87) for both; we need this to interpret ACKs.
  bool? _pendingBindRequest;
  Timer? _postBindFileRefreshTimer;

  void _schedulePostBindFileRefresh() {
    _postBindFileRefreshTimer?.cancel();
    _postBindFileRefreshTimer = Timer(const Duration(milliseconds: 700), () {
      if (!connected || !bound || isExporting || needsWifiJoin) return;
      unawaited(listFiles());
    });
  }

  Future<void> bindDevice() async {
    if (recording || recordingPaused || deviceTakeMayBeOpen) {
      errorMessage = '录音中不能绑定或解绑，请先结束录音';
      notifyListeners();
      return;
    }
    _pendingBindRequest = true;
    await _send(DeviceCommands.bind(), label: '正在绑定…');
  }

  /// Unbind with the stock Feishu payload. This preserves recordings and
  /// disconnects BLE after a successful ACK.
  Future<void> unbindDevice() async {
    if (recording || recordingPaused || deviceTakeMayBeOpen) {
      errorMessage = '录音中不能绑定或解绑，请先结束录音';
      notifyListeners();
      return;
    }
    // Unbinding rewrites the device's ownership; a start deferred behind the
    // old take must not fire afterwards, and no cold-start arm, App-stop wait
    // or stopped-file id may survive it.
    _clearQueuedStart();
    _disarmColdKick();
    _clearAppStopWait();
    _discardStartAckGate(tornDown: true);
    _clearAppDeviceTakeOpen();
    _pausedAppTakeMemo = null;
    _lastStoppedFileId = null;
    _coldTakePreStartToken = null;
    _coldTakePreStartLedger = const <int>{};
    _lastStoppedPreStartIds = const <int>{};
    _clearAttemptBackgroundSink();
    _takeStatusNamedToken = null;
    _takeStatusNamedFileId = null;
    _takeLiveEvidenceEpoch = -1;
    _postBindFileRefreshTimer?.cancel();
    _pendingBindRequest = false;
    await _send(DeviceCommands.unbind(), label: '正在解绑…');
  }

  Future<void> resetDevice() async {
    if (_liveProcessing || _finalizingRecordings.isNotEmpty) {
      errorMessage = '录音保存后再重置';
      notifyListeners();
      return;
    }
    // A dropped take or an in-flight automatic pull still owns the device and
    // the wire; the same busy protection used by device deletes applies.
    if (deviceTakeMayBeOpen) {
      errorMessage = '录音状态待确认，请先结束录音';
      notifyListeners();
      return;
    }
    if (_autoTransferRunning) {
      errorMessage = '正在自动传输，请稍后再试';
      notifyListeners();
      return;
    }
    _clearDeviceActionState();
    final action = _recordPendingDeviceAction(_DeviceActionKind.reset);
    final sent = await _sendChecked(
      DeviceCommands.resetDevice(),
      label: '正在恢复出厂…',
    );
    if (!sent && identical(_pendingDeviceAction, action)) {
      _pendingDeviceAction = null;
    }
  }

  Future<void> setFindMy(bool on) =>
      _send(DeviceCommands.setFindMy(on), label: on ? '正在开启查找…' : '正在关闭查找…');

  // ── Wi‑Fi batch export ────────────────────────────────────────────────

  /// Snapshot of files to transfer, taken while still BLE-connected. Joining
  /// the device's SoftAP for the actual transfer causes a natural BLE drop,
  /// which wipes `files`/`selectedFileIds` — continueWifiExport() must not
  /// re-derive its target list from those afterwards or it sees nothing.
  List<OfflineFileEntry> _pendingExportTargets = [];

  bool _hasPendingWifiExport = false;

  /// Whether a resumable batch export journal currently has remaining work.
  ///
  /// Synchronous cached fact refreshed only at run boundaries; a transient
  /// read failure may hide the resume entry briefly, but never destroys the
  /// plan.
  bool get hasPendingWifiExport => _hasPendingWifiExport;

  WifiExportPlan? _wifiResumePlan;
  bool _wifiResumeTransferRunning = false;
  int? _wifiResumeTransferRun;

  /// Run token of the active pending-export resume, when one is preparing.
  int? _wifiContinuePendingRun;

  /// Run token of the pending resume once it owns the busy phase (handshake,
  /// SoftAP open and network wait), so an unrelated write or shared handshake
  /// edge cannot release the export window early.
  int? _wifiContinueBusyRun;

  /// True while a Wi-Fi export preparation/resume/session owns the recording
  /// entry gate. A pending resume's early journal await keeps the published
  /// phase at ready but must still exclude a new recording.
  bool get _wifiExportBlocksRecording =>
      isWifiExportSession ||
      isExporting ||
      needsWifiJoin ||
      _wifiPrepareToken != null ||
      _wifiContinuePendingRun != null ||
      _wifiContinueBusyRun != null ||
      _wifiResumeTransferRunning;

  /// Shared encryption handshake currently awaited by a pending resume.
  Future<bool>? _wifiContinueHandshake;

  /// Monotonic ownership token for a fresh export's preparation window.
  int? _wifiPrepareToken;
  int _wifiPrepareSeq = 0;

  /// Generation selecting the latest journal probe result.
  int _pendingWifiRefreshSeq = 0;

  /// Invalidates late handshake compensations when another Wi-Fi outcome
  /// writer takes over the same run.
  int _wifiOutcomeEpoch = 0;

  Future<void> _refreshPendingWifiExport() async {
    if (_disposed) return;
    final seq = ++_pendingWifiRefreshSeq;
    var next = false;
    try {
      final plan = await _wifi.pendingBatch();
      if (_disposed || seq != _pendingWifiRefreshSeq) return;
      next = plan != null;
    } catch (e) {
      logAppError('pending Wi-Fi export probe', e);
      if (_disposed || seq != _pendingWifiRefreshSeq) return;
    }
    if (next == _hasPendingWifiExport) return;
    _hasPendingWifiExport = next;
    notifyListeners();
  }

  /// Restores a cancelled/discarded outcome after the shared handshake it was
  /// waiting for publishes its late success/failure.
  ///
  /// The handshake is shared and session-scoped, so cancelling a pending
  /// resume cannot abort it. Only a still-current run with no newer Wi-Fi
  /// outcome owner may be restored.
  void _scheduleSupersededHandshakeUndo({
    required Future<bool> handshake,
    required int run,
    required String? status,
    required String? error,
  }) {
    final epoch = ++_wifiOutcomeEpoch;
    void restore() {
      if (_disposed ||
          run != _wifiExportRun ||
          epoch != _wifiOutcomeEpoch ||
          isWifiExportSession ||
          isExporting ||
          needsWifiJoin ||
          _wifiResumeTransferRunning) {
        return;
      }
      if (statusMessage == status && errorMessage == error) return;
      statusMessage = status;
      errorMessage = error;
      notifyListeners();
    }

    unawaited(
      handshake.then<void>(
        (_) => restore(),
        onError: (Object _) => restore(),
      ),
    );
  }

  @visibleForTesting
  Future<void> refreshPendingWifiExportForTesting() =>
      _refreshPendingWifiExport();

  /// Publishes one Wi‑Fi export progress event.
  ///
  /// The service emits one event per WebSocket slice (~50 Hz) while a file
  /// transfers, and [exportProgress] is read synchronously by the next UI
  /// build. Only the byte counters are progress: they are coalesced into one
  /// leading + one trailing notify per 150 ms window. Everything that changes
  /// what the UI shows (phase, file, message, credentials, endpoint, saved
  /// paths, error) is an edge and publishes immediately — a cancel or a phase
  /// switch may never wait for the window.
  void _onWifiProgress(ExportProgress p) {
    if (_disposed) return;
    final previous = exportProgress;
    exportProgress = p;
    final now = _now();
    final last = _lastWifiProgressNotifyAt;
    if (last == null) {
      // First event after a reset: publish it now and hold the window open
      // with one trailing tick, so a following coalesced progress update is
      // never dropped.
      _notifyWifiProgressNow(now, armTail: true);
      return;
    }
    if (_wifiProgressIsEdge(previous, p)) {
      // The edge supersedes the pending tick: the state it would have
      // published is already included in this notify.
      _notifyWifiProgressNow(now);
      return;
    }
    if (now.difference(last) >= _wifiProgressNotifyInterval) {
      // The leading edge of the next window opens a trailing tick as well.
      _notifyWifiProgressNow(now, armTail: true);
      return;
    }
    _scheduleWifiProgressNotifyTail(now);
  }

  /// Republishes the latest progress immediately, superseding any pending
  /// tail. [armTail] keeps the window open with one trailing tick.
  void _notifyWifiProgressNow(DateTime now, {bool armTail = false}) {
    _wifiProgressNotifyTail?.cancel();
    _wifiProgressNotifyTail = null;
    _lastWifiProgressNotifyAt = now;
    notifyListeners();
    if (armTail) _scheduleWifiProgressNotifyTail(now);
  }

  /// True when [b] changes something the Wi‑Fi export UI renders.
  ///
  /// The byte counters are deliberately excluded: they are the progress that
  /// the throttle exists for. New [ExportProgress] fields must be added here,
  /// or a real edge would be delayed to the window end.
  bool _wifiProgressIsEdge(ExportProgress a, ExportProgress b) {
    final ae = a.endpoint;
    final be = b.endpoint;
    final sameEndpoint = ae == null || be == null
        ? ae == null && be == null
        : ae.ssid == be.ssid &&
              ae.password == be.password &&
              ae.ip == be.ip &&
              ae.port == be.port;
    return a.phase != b.phase ||
        a.message != b.message ||
        a.ssid != b.ssid ||
        a.password != b.password ||
        !sameEndpoint ||
        a.currentFileId != b.currentFileId ||
        a.currentFileIndex != b.currentFileIndex ||
        a.totalFiles != b.totalFiles ||
        !listEquals(a.savedPaths, b.savedPaths) ||
        a.error != b.error;
  }

  /// Schedules the single trailing notify for a progress-only update.
  ///
  /// Same shape as [_scheduleRealtimeNotifyTail]: not cancel + re-arm (a 50 Hz
  /// producer would push the window out forever), one timer only, and the
  /// callback verifies its own identity and clears the slot before publishing.
  void _scheduleWifiProgressNotifyTail(DateTime now) {
    if (_disposed || _wifiProgressNotifyTail != null) return;
    final last = _lastWifiProgressNotifyAt;
    if (last == null) return;
    var delay = _wifiProgressNotifyInterval - now.difference(last);
    // `_now` is wall-clock injectable. A clock that moved backwards would
    // stretch the delay by the rollback amount; clamp it so the latest progress
    // lands at most one interval late.
    if (delay > _wifiProgressNotifyInterval) {
      delay = _wifiProgressNotifyInterval;
    } else if (delay.isNegative) {
      delay = Duration.zero;
    }
    late final Timer timer;
    timer = Timer(delay, () {
      if (!identical(_wifiProgressNotifyTail, timer)) return;
      _wifiProgressNotifyTail = null;
      if (_disposed) return;
      _lastWifiProgressNotifyAt = _now();
      notifyListeners();
    });
    _wifiProgressNotifyTail = timer;
  }

  /// Cancels a pending trailing notify and forgets the throttle baseline.
  ///
  /// Called when a run is replaced, cancelled, cleared or disposed: the next
  /// progress event must publish immediately instead of inheriting the window
  /// (or the timer) of a run that is gone.
  void _resetWifiProgressThrottle() {
    _wifiProgressNotifyTail?.cancel();
    _wifiProgressNotifyTail = null;
    _lastWifiProgressNotifyAt = null;
  }

  int _wifiExportRun = 0;

  /// Open device SoftAP and wait for IP:port. UI should then prompt join.
  Future<WifiEndpoint?> beginWifiExport() async {
    if (_liveProcessing) {
      errorMessage = '录音保存后再导出';
      notifyListeners();
      return null;
    }
    if (deviceTakeMayBeOpen) {
      errorMessage = '录音状态待确认，请先结束录音';
      notifyListeners();
      return null;
    }
    // Opening the SoftAP disconnects BLE: it must never start while the serial
    // batch owns the link (its first item may not have set
    // `downloadingFileId` yet).
    if (_bleBatchDownloadRunning) {
      errorMessage = '批量下载进行中，请稍后再导出';
      notifyListeners();
      return null;
    }
    wifiExportVerified = false;
    wifiExportSavedPaths = const [];
    wifiExportRejectedPaths = const [];
    final run = ++_wifiExportRun;
    _wifiContinuePendingRun = null;
    _wifiContinueBusyRun = null;
    _wifiContinueHandshake = null;
    _wifiResumeTransferRunning = false;
    _wifiResumeTransferRun = null;
    _wifiResumePlan = null;
    // A new run owns its own progress window; the previous run's pending tail
    // and baseline may not leak into it.
    _resetWifiProgressThrottle();
    if (!_ble.isConnected) {
      errorMessage = '请先通过 BLE 连接';
      notifyListeners();
      return null;
    }
    final targets =
        (selectedFileIds.isNotEmpty ? selectedUnexportedFiles : unexportedFiles)
            .where(
              (file) => !_isRecordingAudioLocked(
                file.fileId,
                localPathFor(file.fileId),
              ),
            )
            .toList();
    if (targets.isEmpty) {
      errorMessage = selectedFileIds.isNotEmpty ? '所选录音均已导出' : '所有录音均已导出';
      notifyListeners();
      return null;
    }
    _pendingExportTargets = List.of(targets);

    errorMessage = null;
    final prepareToken = ++_wifiPrepareSeq;
    _wifiPrepareToken = prepareToken;
    bool current() =>
        !_disposed &&
        run == _wifiExportRun &&
        _wifiPrepareToken == prepareToken;
    try {
      phase = AppPhase.busy;
      statusMessage = '正在准备下载…';
      notifyListeners();

      // Ensure ECDH session before SoftAP so file keys can be unwrapped.
      if (!encryptReady) {
        final ok = await establishEncryptSession();
        if (!current()) return null;
        // The shared handshake publishes `ready` on success, timeout and
        // failure. This export still owns the preparation window until the
        // SoftAP is opened, so restore `busy` while the token is ours.
        phase = AppPhase.busy;
        if (!ok) {
          statusMessage = '录音暂时无法解密，请重新连接设备后重试';
          notifyListeners();
        }
      }
      if (!current()) return null;

      statusMessage = '正在开启设备 Wi‑Fi…';
      notifyListeners();

      try {
        _wifi.autoJoinHotspot = (await AppSettingsStore.load()).autoJoinSoftAp;
      } catch (_) {
        _wifi.autoJoinHotspot = false;
      }
      if (!current()) return null;

      try {
        final ep = await _wifi.openSoftAp(
          onConfigured: () async {
            if (!current()) return;
            // Match Soundcore SDK handleConfigSuccess(): preserve the encryption
            // session, disconnect BLE, then let the recorder finish SoftAP startup.
            _stopBatteryPoll();
            await _ble.disconnect();
          },
        );
        if (!current()) return null;
        statusMessage = '请连接 Wi‑Fi「${ep.ssid}」，然后点「继续导出」';
        // Stay "busy" while awaiting join so other ops don't collide.
        notifyListeners();
        return ep;
      } catch (e) {
        if (!current()) return null;
        logAppError('Wi-Fi export start', e);
        final message = wifiExportErrorText(e);
        errorMessage = message;
        // The join sheet reads exportProgress.error, not errorMessage.
        exportProgress = exportProgress.copyWith(
          phase: ExportPhase.error,
          error: message,
        );
        phase = connected ? AppPhase.ready : AppPhase.idle;
        statusMessage = null;
        notifyListeners();
        return null;
      }
    } finally {
      if (_wifiPrepareToken == prepareToken) _wifiPrepareToken = null;
    }
  }

  /// Continue an interrupted batch from its persisted journal: open the
  /// hotspot, wait for the network, transfer under the plan's own manifests
  /// and reconnect BLE. Every entry refusal leaves state untouched.
  Future<void> continuePendingWifiExport() async {
    if (_disposed ||
        _wifiContinuePendingRun == _wifiExportRun ||
        _wifiPrepareToken != null ||
        phase == AppPhase.busy ||
        isWifiExportSession ||
        isExporting ||
        _wifiResumeTransferRunning ||
        _liveProcessing ||
        deviceTakeMayBeOpen ||
        recording ||
        recordingPaused ||
        realtimeState.active ||
        _bleBatchDownloadRunning ||
        downloadingFileId != null ||
        _autoTransferRunning ||
        !_ble.isConnected) {
      return;
    }
    final run = ++_wifiExportRun;
    _wifiContinuePendingRun = run;
    try {
      await _continuePendingWifiExport(run: run);
    } finally {
      if (_wifiContinuePendingRun == run) _wifiContinuePendingRun = null;
      if (_wifiContinueBusyRun == run) _wifiContinueBusyRun = null;
      // The inner finally runs while `_wifiContinuePendingRun` is still set
      // (and the early no-plan exit skips it entirely), so release here once
      // this run's tokens are cleared. A superseded run must not touch a newer
      // export's busy state.
      if (!_disposed && run == _wifiExportRun) _releaseBusyIfIdle();
    }
  }

  Future<void> _continuePendingWifiExport({required int run}) async {
    bool current() => !_disposed && run == _wifiExportRun;

    final plan = await _wifi.pendingBatch();
    if (!current()) return;
    if (plan == null) {
      await _refreshPendingWifiExport();
      return;
    }
    try {
      _wifi.autoJoinHotspot = (await AppSettingsStore.load()).autoJoinSoftAp;
    } catch (_) {
      _wifi.autoJoinHotspot = false;
    }
    if (!current()) return;
    wifiExportVerified = false;
    wifiExportSavedPaths = const [];
    wifiExportRejectedPaths = const [];
    _resetWifiProgressThrottle();
    _pendingExportTargets = [for (final item in plan.items) item.entry];
    errorMessage = null;
    _wifiContinueBusyRun = run;
    phase = AppPhase.busy;
    statusMessage = '正在继续导出…';
    notifyListeners();
    try {
      if (!encryptReady) {
        final handshake = establishEncryptSession();
        _wifiContinueHandshake = handshake;
        bool ok;
        try {
          ok = await handshake;
        } finally {
          if (identical(_wifiContinueHandshake, handshake)) {
            _wifiContinueHandshake = null;
          }
        }
        if (!current()) return;
        // Even if the shared handshake published `ready` (or failed), the
        // pending resume still owns the busy preparation window until its
        // SoftAP/join/transfer finishes.
        phase = AppPhase.busy;
        if (!ok) {
          statusMessage = '录音暂时无法解密，请重新连接设备后重试';
          notifyListeners();
        }
      }
      final ep = await _wifi.openSoftAp(
        onConfigured: () async {
          if (!current()) return;
          _stopBatteryPoll();
          await _ble.disconnect();
        },
      );
      if (!current()) return;
      _wifiResumePlan = plan;
      statusMessage = '请连接 Wi-Fi「${ep.ssid}」，等待网络就绪…';
      notifyListeners();
      final ready = await _wifi.waitForSoftApNetwork(endpoint: ep);
      if (!current()) return;
      if (!ready) {
        // A manual continue may have started (or already completed) the
        // resume transfer while this wait was pending; its wait failure is
        // then stale and must not rewind the transfer's phase or copy.
        if (_wifiResumeTransferRunning || _wifiResumePlan == null) return;
        statusMessage = '未能自动连接设备热点，请手动加入后点「继续导出」';
        exportProgress = exportProgress.copyWith(
          phase: ExportPhase.awaitJoin,
          endpoint: exportProgress.endpoint ?? ep,
          ssid: exportProgress.ssid ?? ep.ssid,
          password: exportProgress.password ?? ep.password,
        );
        notifyListeners();
        return;
      }
      await _runWifiResumeTransfer(run: run);
    } catch (e) {
      if (!current()) return;
      _wifiResumePlan = null;
      _pendingExportTargets = [];
      logAppError('Wi-Fi export transfer', e);
      final message = wifiExportErrorText(e);
      wifiExportVerified = false;
      wifiExportSavedPaths = const [];
      wifiExportRejectedPaths = const [];
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出失败',
        savedPaths: const [],
        error: message,
      );
      errorMessage = message;
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = '导出失败';
      notifyListeners();
    } finally {
      if (_wifiContinueBusyRun == run) _wifiContinueBusyRun = null;
      if (!_disposed && run == _wifiExportRun) {
        _reconnectBleAfterWifiExport();
        await _refreshPendingWifiExport();
        if (!_disposed && run == _wifiExportRun) {
          if (!isWifiExportSession && !needsWifiJoin) _releaseBusyIfIdle();
          notifyListeners();
        }
      }
    }
  }

  /// Drops the persisted resume plan without touching any local export file.
  Future<void> discardPendingWifiExport() async {
    if (_disposed || isWifiExportSession || isExporting) return;

    final entryRun = _wifiExportRun;
    final entryPrepare = _wifiPrepareToken;
    final hadContinue = _wifiContinuePendingRun == entryRun;
    final handshake = hadContinue ? _wifiContinueHandshake : null;
    final priorError = errorMessage;
    final ownsPreparingBusy =
        hadContinue &&
        entryPrepare == null &&
        phase == AppPhase.busy &&
        !isWifiExportSession &&
        !needsWifiJoin &&
        !_wifiResumeTransferRunning;

    var runAfterInvalidation = entryRun;
    if (hadContinue) {
      _wifiExportRun++;
      runAfterInvalidation = _wifiExportRun;
      _wifiContinuePendingRun = null;
      if (_wifiContinueBusyRun == entryRun) _wifiContinueBusyRun = null;
    }

    var outcomeStatus = statusMessage;
    if (ownsPreparingBusy) {
      final before = phase;
      _releaseBusyIfIdle();
      if (phase != before) {
        statusMessage = null;
        outcomeStatus = null;
      }
    }
    if (handshake != null) {
      _scheduleSupersededHandshakeUndo(
        handshake: handshake,
        run: runAfterInvalidation,
        status: outcomeStatus,
        error: priorError,
      );
    }

    await _wifi.discardPendingBatch();
    if (_disposed) return;
    _hasPendingWifiExport = false;

    final owned =
        _wifiExportRun == runAfterInvalidation &&
        _wifiPrepareToken == entryPrepare;
    if (owned) {
      _wifiResumePlan = null;
      if (entryPrepare == null && _wifiPrepareToken == null) {
        _pendingExportTargets = [];
      }
    }

    await _refreshPendingWifiExport();
    if (_disposed) return;
    notifyListeners();
  }

  /// Waits for the current export endpoint's SoftAP network, if one exists.
  Future<bool> awaitSoftApNetwork() async {
    if (_disposed) return false;
    final ep = exportProgress.endpoint;
    if (ep == null) return false;
    return _wifi.waitForSoftApNetwork(endpoint: ep);
  }

  /// After user joined SoftAP, run WebSocket transfer for selection (or all).
  Future<List<String>> continueWifiExport() async {
    final run = _wifiExportRun;
    _wifiOutcomeEpoch++;
    if (_wifiResumePlan != null) {
      final result = await _runWifiResumeTransfer(run: run);
      if (result.ran && run == _wifiExportRun && !_disposed) {
        _reconnectBleAfterWifiExport();
        unawaited(_refreshPendingWifiExport());
      }
      return result.paths;
    }
    final ep = exportProgress.endpoint;
    if (ep == null) {
      const msg = '设备 Wi‑Fi 未就绪，请重新开始导出';
      errorMessage = msg;
      // The join sheet only reads exportProgress.error, not errorMessage —
      // without this it silently resets with no visible feedback.
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
      );
      notifyListeners();
      return const [];
    }
    final targets = _pendingExportTargets;
    if (targets.isEmpty) {
      const msg = '未选择文件';
      errorMessage = msg;
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
      );
      notifyListeners();
      return const [];
    }
    wifiExportVerified = false;
    wifiExportSavedPaths = const [];
    wifiExportRejectedPaths = const [];

    phase = AppPhase.busy;
    statusMessage = encryptReady ? '正在通过 Wi‑Fi 传输并解密…' : '正在通过 Wi‑Fi 传输…';
    notifyListeners();

    try {
      final rawPaths = await _wifi.transferFiles(endpoint: ep, files: targets);
      if (run != _wifiExportRun) return const [];
      final paths = await _applyWifiTransferResult(
        run: run,
        targets: targets,
        rawPaths: rawPaths,
      );
      if (run != _wifiExportRun) return const [];
      _reconnectBleAfterWifiExport();
      unawaited(_refreshPendingWifiExport());
      return paths;
    } catch (e) {
      if (run != _wifiExportRun) return const [];
      logAppError('Wi-Fi export transfer', e);
      final message = wifiExportErrorText(e);
      // A failed transfer never leaves unverified paths looking saved.
      wifiExportVerified = true;
      wifiExportSavedPaths = const [];
      wifiExportRejectedPaths = const [];
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出失败',
        savedPaths: const [],
        error: message,
      );
      errorMessage = message;
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = '导出失败';
      notifyListeners();
      _reconnectBleAfterWifiExport();
      unawaited(_refreshPendingWifiExport());
      return const [];
    }
  }

  Future<({bool ran, List<String> paths})> _runWifiResumeTransfer({
    required int run,
  }) async {
    if (_wifiResumeTransferRunning) {
      return (ran: false, paths: const <String>[]);
    }
    final plan = _wifiResumePlan;
    if (plan == null) return (ran: false, paths: const <String>[]);
    _wifiResumeTransferRunning = true;
    _wifiResumeTransferRun = run;
    final targets = [for (final item in plan.items) item.entry];
    try {
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      final rawPaths = await _wifi.continuePendingBatch();
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      final paths = await _applyWifiTransferResult(
        run: run,
        targets: targets,
        rawPaths: rawPaths,
      );
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      _wifiResumePlan = null;
      _pendingExportTargets = [];
      notifyListeners();
      return (ran: true, paths: paths);
    } catch (e) {
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      _wifiResumePlan = null;
      _pendingExportTargets = [];
      logAppError('Wi-Fi export transfer', e);
      final message = wifiExportErrorText(e);
      wifiExportVerified = false;
      wifiExportSavedPaths = const [];
      wifiExportRejectedPaths = const [];
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出失败',
        savedPaths: const [],
        error: message,
      );
      errorMessage = message;
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = '导出失败';
      notifyListeners();
      return (ran: true, paths: const <String>[]);
    } finally {
      if (_wifiResumeTransferRun == run) {
        _wifiResumeTransferRunning = false;
        _wifiResumeTransferRun = null;
      }
    }
  }

  Future<List<String>> _applyWifiTransferResult({
    required int run,
    required List<OfflineFileEntry> targets,
    required List<String> rawPaths,
  }) async {
    if (_disposed || run != _wifiExportRun) return const [];
    final targetsById = {for (final f in targets) f.fileId: f};
    final paths = <String>[];
    final conversionFailures = <String>[];
    final rejected = <String>[];
    for (final path in rawPaths) {
      final rawId = fileIdFromPath(path);
      final target = rawId == null ? null : targetsById[rawId];
      // The service's bytes are untrusted until the raw file matches the
      // manifest exactly. Checking the WAV first would let a duration-rounded
      // derivative hide a truncated `.opus`; WAV is optional here, exact raw
      // bytes are not.
      if (target == null ||
          !(await _isCompleteLocalExportFile(target, path))) {
        rejected.add(p.basename(path));
        continue;
      }
      final converted = await _autoConvertExportToWav(
        path,
        register: false,
        conversionFailures: conversionFailures,
      );
      if (converted != path) {
        if (await _isCompleteLocalExportFile(target, converted)) {
          paths.add(converted);
          continue;
        }
        // The derived WAV cannot prove the recording. Keep it out of the
        // catalogue so it cannot outrank the verified raw `.opus`; the raw
        // file remains the complete local copy.
        await _deleteQuietly(File(converted));
        conversionFailures.add(p.basename(path));
      }
      paths.add(path);
    }
    if (_disposed || run != _wifiExportRun) return const [];
    final conversionFailed = conversionFailures.isNotEmpty;
    final incomplete = rejected.isNotEmpty;
    // Only these verified paths may be shown as saved. The raw service
    // `savedPaths` may still contain an unregistered/partial file.
    wifiExportSavedPaths = List.unmodifiable(paths);
    // File names only: this list answers "which files failed", never "why".
    // The raw exception stays in the app log (see _convertExportToWav).
    // The set keeps first-seen order and lists a file once even when it both
    // failed to convert and failed verification.
    wifiExportRejectedPaths = List.unmodifiable({
      ...conversionFailures,
      ...rejected,
    });
    wifiExportVerified = true;
    final allRejected = paths.isEmpty && targets.isNotEmpty;
    // One fixed Chinese reason plus one action. Failing names belong in
    // wifiExportRejectedPaths and raw exceptions in the log; neither may be
    // spliced back into this banner/sheet/SnackBar/menu-bar copy.
    String? exportError;
    if (conversionFailed && incomplete) {
      exportError = 'WAV 转码失败，部分文件未通过完整性校验，请重新导出。';
    } else if (conversionFailed) {
      exportError = 'WAV 转码失败，请重新导出。';
    } else if (incomplete) {
      exportError = '未通过完整性校验，请重新导出。';
    } else if (allRejected) {
      exportError = '没有可用的导出文件，请重试';
    }
    _registerExportedPaths(paths);
    // The export just wrote whole files: show their size now rather than
    // waiting out the throttle window.
    _scheduleLocalStorageRefresh(immediate: true);
    _pendingExportTargets = [];
    phase = connected ? AppPhase.ready : AppPhase.idle;
    statusMessage = paths.isEmpty
        ? '导出完成但没有完整文件'
        : '已导出 ${paths.length} 个完整文件'
              '${encryptReady ? "（已解密）" : ""}';
    // WAV conversion runs per file after the transfer; surface failures and
    // rejected partial files instead of silently registering them.
    errorMessage = exportError;
    exportProgress = exportProgress.copyWith(
      phase: allRejected ? ExportPhase.error : ExportPhase.done,
      message: paths.isEmpty ? '导出完成但没有完整文件' : '已导出 ${paths.length} 个完整文件',
      // Override the service's raw list: UI must consume the verified one.
      savedPaths: List.unmodifiable(paths),
      error: exportError,
      clearError: exportError == null,
    );
    selecting = false;
    selectedFileIds.clear();
    notifyListeners();
    return paths;
  }

  // ── Playback (local exported files only) ──────────────────────────────

  /// Which local export row shows inline transport (path key).
  String? expandedLocalPath;

  void toggleLocalExpanded(String path) {
    expandedLocalPath = expandedLocalPath == path ? null : path;
    notifyListeners();
  }

  void toggleFileExpanded(int fileId) {
    if (selecting) {
      toggleFileSelected(fileId);
      return;
    }
    expandedFileId = expandedFileId == fileId ? null : fileId;
    notifyListeners();
  }

  String? localPathFor(int fileId) => localPathsByFileId[fileId];

  /// Whether [fileId] has an exact local copy of the device file on disk.
  ///
  /// [localPathFor] is an in-memory registry: the file can be removed in
  /// Finder (or its temp directory cleaned) while the entry stays behind.
  /// User-facing promises such as "本地已保存副本，删除设备录音不影响本地文件"
  /// must only use this exact check, never the bare mapping and never the old
  /// "exists and non-empty" rule: a truncated `.opus`, a 12-byte WAV stub or a
  /// raw `.opus.bin` is not a saved recording.
  ///
  /// This is the same rule the delete path uses ([_matchesExactLocalCopy]);
  /// the catalogue's preferred path is tried first, then the canonical
  /// `<id>.opus` beside it, so a bad derived WAV cannot hide a byte-exact
  /// `.opus`. Disk facts are cached, the answer itself is always recomputed.
  bool hasLocalExportCopy(int fileId) {
    _beginLocalFactsRead();
    return _hasExactLocalCopy(fileId, fresh: false);
  }

  /// [hasLocalExportCopy], bypassing the cached disk facts.
  ///
  /// The delete confirmation calls this at the moment it opens so a header
  /// cached before a conversion/rewrite cannot promise a copy that is no
  /// longer exact. (The dialog is still a snapshot; see the residual risk in
  /// the W14-A report.)
  bool hasLocalExportCopyFresh(int fileId) {
    _beginLocalFactsRead();
    return _hasExactLocalCopy(fileId, fresh: true);
  }

  bool _hasExactLocalCopy(int fileId, {required bool fresh}) {
    for (final file in files) {
      if (file.fileId != fileId) continue;
      return _hasExactLocalCopyEntry(file, fresh: fresh);
    }
    return false;
  }

  /// [hasLocalExportCopy] for an entry the caller already has.
  ///
  /// Kept separate so [unexportedFiles] can scan the inventory once instead of
  /// looking every id up again.
  bool _hasExactLocalCopyEntry(OfflineFileEntry file, {bool fresh = false}) {
    for (final path in _localCopyCandidates(file.fileId)) {
      var facts = _localFileFactsFor(path, fresh: fresh);
      if (facts == null) continue;
      bool matches(_LocalFileFacts candidate) => _matchesExactLocalCopy(
        name: p.basename(path),
        length: candidate.length,
        wavDurationMs: candidate.wavDurationMs,
        file: file,
      );
      if (matches(facts)) return true;
      if (fresh) continue;
      final normalized = p.normalize(p.absolute(path));
      if (!_localFactsRecheckedCandidates.add(normalized)) continue;
      facts = _verifyLocalFileFactsNow(path);
      if (facts != null && matches(facts)) return true;
    }
    return false;
  }

  /// Candidate paths for a local copy of [fileId], in probe order.
  ///
  /// The catalogue exposes one path per id, so the canonical `<id>.opus` beside
  /// it is added too; every candidate is bound to [fileId] by its name. An id
  /// the inventory no longer lists has no manifest to judge against, so it has
  /// no candidates (conservative).
  List<String> _localCopyCandidates(int fileId) {
    final paths = <String>[];
    void add(String? path) {
      if (path == null || path.isEmpty) return;
      if (ExportCatalog.fileIdFromPath(path) != fileId) return;
      if (paths.contains(path)) return;
      paths.add(path);
    }

    final catalogPath = localPathsByFileId[fileId];
    add(catalogPath);
    if (catalogPath != null) {
      add(p.join(p.dirname(catalogPath), '$fileId.opus'));
    }
    return paths;
  }

  int? fileIdFromPath(String path) => _fileIdFromPath(path);

  /// Exact local-copy check for picking download candidates.
  ///
  /// Kept as the async entry point for the batch menu; it now shares
  /// [_resolveCompleteOfflineCopy] with the delete path, so both accept any
  /// exact candidate (bad derived WAV + byte-exact `.opus` counts as saved).
  Future<bool> hasCompleteLocalExportCopy(int fileId) async {
    _beginLocalFactsRead();
    for (final file in files) {
      if (file.fileId != fileId) continue;
      return await _resolveCompleteOfflineCopy(file) != null;
    }
    return false;
  }

  bool isFilePlaying(int fileId) => playingFileId == fileId && isPlaying;

  bool isFileLoaded(int fileId) => playingFileId == fileId;

  /// Forget a playback selection whose file no longer exists.
  ///
  /// The same-row tap path relies on this: without clearing the loaded path,
  /// tapping a deleted track that is still "playing" would take the
  /// same-track toggle branch and never surface the missing-file error.
  ///
  /// Returns the generation it installed. A caller that awaited the player stop
  /// must compare it with [_playbackGeneration]: a newer request (or a stop)
  /// may have taken over while this one was suspended, and this call's writes
  /// are then stale.
  Future<int> _clearStalePlayback() async {
    final gen = ++_playbackGeneration;
    try {
      await _player.stop();
    } catch (_) {}
    if (_disposed || gen != _playbackGeneration) return gen;
    playingPath = null;
    playingFileId = null;
    isPlaying = false;
    position = Duration.zero;
    duration = Duration.zero;
    return gen;
  }

  /// Load local [path] and start playback. Tapping the same track pauses.
  ///
  /// Completed exports are standard WAV. Legacy raw Opus files are still muxed
  /// to Ogg on demand for playback compatibility.
  Future<void> playExported(String path, {int? fileId}) async {
    if (_isRecordingAudioLocked(fileId ?? fileIdFromPath(path), path)) {
      errorMessage = '录音保存后即可播放';
      notifyListeners();
      return;
    }
    final gen = ++_playbackGeneration;
    final loadToken = ++_playbackLoadToken;
    _activePlaybackLoad = loadToken;
    try {
      final file = File(path);
      if (!await file.exists()) {
        if (_disposed || gen != _playbackGeneration) return;
        // Same-track toggle is evaluated only after the file check: a deleted
        // loaded track must report the failure, not silently pause.
        final cleared = await _clearStalePlayback();
        if (_disposed || cleared != _playbackGeneration) return;
        errorMessage = '找不到录音，请重新下载';
        statusMessage = '无法播放';
        notifyListeners();
        return;
      }
      final length = await file.length();
      if (_disposed || gen != _playbackGeneration) return;
      if (length == 0) {
        final cleared = await _clearStalePlayback();
        if (_disposed || cleared != _playbackGeneration) return;
        errorMessage = '文件为空，无法播放';
        statusMessage = '无法播放';
        notifyListeners();
        return;
      }
      // `.opus.bin` is still device ciphertext. Reject it before the shared
      // catch below can replace the reason with the generic "重新下载" copy;
      // the row stays available for explicit delete/diagnosis only.
      if (ExportCatalog.isEncryptedRawPath(path)) {
        errorMessage = '加密未解密，不可播放';
        statusMessage = '无法播放';
        notifyListeners();
        return;
      }

      // Keep the local row expanded so transport controls stay visible.
      expandedLocalPath = path;

      // Same logical track (raw .opus or its .ogg sidecar). The internal
      // toggle bypasses the public load gate: this request owns the token.
      final logicalId = fileId ?? _fileIdFromPath(path);
      if (playingPath != null &&
          (playingPath == path ||
              playingFileId == logicalId && logicalId != null)) {
        await _togglePlayPauseGuarded();
        return;
      }

      final gate = playbackPrepareGate;
      if (gate != null) {
        await gate(path);
        if (_disposed || gen != _playbackGeneration) return;
      }

      errorMessage = null;
      statusMessage = '正在准备播放 ${path.split('/').last}…';
      notifyListeners();

      final playPath = await OggOpus.ensurePlayable(path);
      if (_disposed || gen != _playbackGeneration) return;
      final len = await File(playPath).length();
      if (_disposed || gen != _playbackGeneration) return;
      if (len < 64) {
        throw StateError('封装后的音频无效（${len}B）');
      }

      await _player.stop();
      if (_disposed || gen != _playbackGeneration) return;
      final durationFromFile = await _player.setFilePath(playPath);
      if (_disposed || gen != _playbackGeneration) return;
      await _player.setSpeed(playbackSpeed);
      if (_disposed || gen != _playbackGeneration) return;
      playingPath = path; // keep UI key on original export path
      playingFileId = logicalId;
      position = Duration.zero;
      duration = durationFromFile ?? _player.duration ?? Duration.zero;
      // Duration may arrive async on some platforms.
      if (duration <= Duration.zero) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        if (_disposed || gen != _playbackGeneration) return;
        duration = _player.duration ?? Duration.zero;
      }
      await _player.play();
      if (_disposed || gen != _playbackGeneration) return;
      final sec = duration.inMilliseconds / 1000.0;
      statusMessage = duration > Duration.zero
          ? '正在播放 · ${sec.toStringAsFixed(1)}s'
          : '正在播放 ${path.split('/').last}';
      notifyListeners();
    } catch (e) {
      // A superseded request must not overwrite the newer request's state.
      if (_disposed || gen != _playbackGeneration) return;
      errorMessage = '无法播放录音，请重新下载后重试';
      statusMessage = '无法播放';
      playingPath = null;
      playingFileId = null;
      isPlaying = false;
      duration = Duration.zero;
      notifyListeners();
    } finally {
      if (_activePlaybackLoad == loadToken) {
        _activePlaybackLoad = null;
      }
    }
  }

  int? _fileIdFromPath(String path) => ExportCatalog.fileIdFromPath(path);

  /// Play/pause shared by the public [togglePlayPause] entry (refused while a
  /// new track is being prepared) and the same-track tap inside [playExported].
  ///
  /// The generation is captured, not bumped: a control action must not
  /// invalidate the load it belongs to. Every await re-checks it so a
  /// stop/track switch/dispose that overtakes the call wins silently.
  Future<void> _togglePlayPauseGuarded() async {
    final gen = _playbackGeneration;
    try {
      if (isPlaying) {
        await _player.pause();
        if (!_isPlaybackControlCurrent(gen)) return;
        _clearPlayingStatus();
      } else {
        // Restart if finished.
        if (duration > Duration.zero &&
            position >= duration - const Duration(milliseconds: 200)) {
          await _player.seek(Duration.zero);
          if (!_isPlaybackControlCurrent(gen)) return;
        }
        await _player.play();
        if (!_isPlaybackControlCurrent(gen)) return;
        final sec = duration.inMilliseconds / 1000.0;
        statusMessage = duration > Duration.zero
            ? '正在播放 · ${sec.toStringAsFixed(1)}s'
            : '正在播放';
      }
      notifyListeners();
    } catch (e) {
      if (!_isPlaybackControlCurrent(gen)) return;
      errorMessage = '无法控制播放，请重新打开录音';
      notifyListeners();
    }
  }

  Future<void> togglePlayPause() async {
    // Playback controls are unavailable while a new track is being prepared.
    if (_disposed || _activePlaybackLoad != null) return;
    if (playingPath == null) return;
    await _togglePlayPauseGuarded();
  }

  Future<void> seekBy(Duration delta) async {
    // Playback controls are unavailable while a new track is being prepared.
    if (_disposed || _activePlaybackLoad != null) return;
    if (playingPath == null) return;
    final total = duration > Duration.zero ? duration : position + delta;
    var target = position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (total > Duration.zero && target > total) target = total;
    await seekTo(target);
  }

  Future<void> seekTo(Duration target) async {
    // Playback controls are unavailable while a new track is being prepared.
    if (_disposed || _activePlaybackLoad != null) return;
    if (playingPath == null) return;
    final gen = _playbackGeneration;
    try {
      await _player.seek(target);
      if (!_isPlaybackControlCurrent(gen)) return;
      // Position-only update: the transport listens to [playbackPosition];
      // no global notify, so dragging the slider cannot rebuild the library.
      position = target;
    } catch (e) {
      if (!_isPlaybackControlCurrent(gen)) return;
      errorMessage = '无法跳转，请重试';
      notifyListeners();
    }
  }

  Future<void> setPlaybackSpeed(double speed) async {
    // Playback controls are unavailable while a new track is being prepared.
    if (_disposed || _activePlaybackLoad != null) return;
    final gen = _playbackGeneration;
    playbackSpeed = speed;
    try {
      await _player.setSpeed(speed);
    } catch (e) {
      if (!_isPlaybackControlCurrent(gen)) return;
      errorMessage = '无法更改播放速度，请重试';
    }
    if (!_isPlaybackControlCurrent(gen)) return;
    notifyListeners();
  }

  Future<void> stopPlayback() async {
    // Bump first: a load already in flight must not publish its track after
    // this stop.
    final gen = ++_playbackGeneration;
    try {
      await _player.stop();
    } catch (_) {}
    if (_disposed || gen != _playbackGeneration) return;
    playingPath = null;
    playingFileId = null;
    isPlaying = false;
    position = Duration.zero;
    duration = Duration.zero;
    _clearPlayingStatus();
    notifyListeners();
  }

  Future<void> cancelWifiExport() async {
    final handshake = _wifiContinueHandshake;
    final priorError = errorMessage;
    final run = ++_wifiExportRun;
    _wifiPrepareToken = null;
    _wifiContinuePendingRun = null;
    _wifiContinueBusyRun = null;
    _wifiContinueHandshake = null;
    _wifiResumeTransferRunning = false;
    _wifiResumeTransferRun = null;
    if (handshake != null) {
      _scheduleSupersededHandshakeUndo(
        handshake: handshake,
        run: run,
        status: '已取消导出',
        error: priorError,
      );
    }
    final outcomeEpoch = _wifiOutcomeEpoch;
    // The cancelled run may not fire its stale progress tail afterwards.
    _resetWifiProgressThrottle();
    wifiExportVerified = false;
    wifiExportSavedPaths = const [];
    wifiExportRejectedPaths = const [];
    await _wifi.cancel();
    if (_disposed || run != _wifiExportRun || outcomeEpoch != _wifiOutcomeEpoch) {
      return;
    }
    _wifiResumePlan = null;
    _pendingExportTargets = [];
    phase = connected ? AppPhase.ready : AppPhase.idle;
    statusMessage = '已取消导出';
    notifyListeners();
    _reconnectBleAfterWifiExport();
    unawaited(_refreshPendingWifiExport());
  }

  /// Rescans for BLE after a Wi-Fi handoff without overwriting the export
  /// outcome copy/phase the caller just published.
  bool _preserveOutcomeOnScan = false;

  void _reconnectBleAfterWifiExport() {
    if (!connected && bound && !_explicitDisconnect && !_ble.isConnecting) {
      _preserveOutcomeOnScan = true;
      unawaited(startScan());
    }
  }

  Future<void> copyWifiCredentials() async {
    final s = exportProgress.ssid;
    final pw = exportProgress.password;
    if (s == null || pw == null) return;
    await Clipboard.setData(ClipboardData(text: 'SSID：$s\n密码：$pw'));
    statusMessage = '凭证已复制';
    notifyListeners();
  }

  void clearExportState() {
    // Clearing is a run boundary: a pending progress tail must not publish the
    // state that was just cleared.
    _resetWifiProgressThrottle();
    exportProgress = ExportProgress();
    wifiExportVerified = false;
    wifiExportSavedPaths = const [];
    wifiExportRejectedPaths = const [];
    notifyListeners();
  }

  /// Newest first. Prefer [OfflineFileEntry.endTime], else [fileId] (unix ts).
  List<OfflineFileEntry> _sortFilesNewestFirst(
    Iterable<OfflineFileEntry> list,
  ) {
    final copy = List<OfflineFileEntry>.from(list);
    copy.sort((a, b) {
      final ta = a.endTime ?? a.fileId;
      final tb = b.endTime ?? b.fileId;
      return tb.compareTo(ta);
    });
    return copy;
  }

  /// Battery percentage at or below which the low-battery alert fires once
  /// per downward crossing.
  static const int lowBatteryPercent = 20;
  bool _lowBatteryLatched = false;
  String? _lowBatteryLatchDeviceId;

  void _observeBatteryPercent(int? percent, String? deviceId) {
    if (deviceId != _lowBatteryLatchDeviceId) {
      _lowBatteryLatchDeviceId = deviceId;
      _lowBatteryLatched = false;
    }
    if (percent == null) return;
    if (percent > lowBatteryPercent) {
      _lowBatteryLatched = false;
      return;
    }
    if (_lowBatteryLatched) return;
    _lowBatteryLatched = true;
    unawaited(SystemNotifications.instance.notify(AppNotificationKind.lowBattery));
  }

  void _onPacket(DecodedPacket p) {
    // Set when this packet is a device_info that was received before the
    // current take began. The recording-bit sync lives at the end of this
    // method (outside the device-info branch), so the flag has to survive it.
    var staleDeviceInfo = false;
    // True only when a branch below changed state that a watcher renders.
    // Pure live-transport frames (1A/07 head, 1A/08|1A/12 slices, 1A/0A done)
    // are consumed by `_realtime`/`BleFilePull` and reach the UI through the
    // 150 ms pipeline in [_onRealtimeState]; a frame no branch recognises
    // changed nothing. Neither may rebuild every `context.watch` subtree from
    // here at packet rate.
    var stateTouched = false;
    // Device info family (type 0x01)
    if (p.cmdType == RxCmd.deviceInfoType) {
      // Every info-bearing subtype shares one connection generation. A late
      // device_info/battery/charging frame from the previous link must not be
      // stamped with the new device's id (the battery/charging handlers below
      // inherit `_infoDeviceId` from the current device).
      final infoFamily =
          p.cmdId == RxCmd.deviceInfoId ||
          p.cmdId == RxCmd.batteryId ||
          p.cmdId == RxCmd.chargingId;
      // Gate before consuming the silent-poll marker: a frame from the
      // previous link/device may not become this device's info, answer the
      // probe, or swallow the next silent answer. `connected` + accept are
      // both explicit; the rxSeq baseline rejects packets received during
      // the connect handshake.
      final rxSeq = p.rxSeq;
      if (infoFamily &&
          (!connected ||
              !_acceptDeviceInfo ||
              (rxSeq != null && rxSeq <= _deviceInfoRxBaseline))) {
        return;
      }
      if (p.cmdId == RxCmd.deviceInfoId) {
        stateTouched = true;
        final infoIndex = _deviceInfoPackets;
        _deviceInfoPackets++;
        // A silent battery poll is background traffic: its answer must not
        // overwrite the user-visible status line. Every device_info consumes
        // the flag, so a later live push updates the status again.
        final silentAnswer = _silentDeviceInfoAwaiting;
        _silentDeviceInfoAwaiting = false;
        final takeCurrent = recording || _appTake != null;
        staleDeviceInfo =
            takeCurrent &&
            (rxSeq != null
                ? rxSeq <= _takeRxBaseline
                : infoIndex <= _takeInfoBaseline);
        var parsed = DeviceInfoModel.parsePacket(p.raw);
        if (staleDeviceInfo) {
          // The frame describes the idle device from before this take. Keep the
          // live take's recording bit so the stale answer cannot stop it.
          parsed = parsed.copyWith(recording: recording);
        }
        info = parsed;
        _infoDeviceId = _currentDeviceId;
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
        _observeBatteryPercent(
          p.raw.length < 20 ? null : parsed.battery,
          _currentDeviceId,
        );
        final probe = _startProbe;
        if (probe != null && !probe.isCompleted) {
          // A packet received before the probe request has rxSeq <= baseline.
          // Its stream delivery may still happen after the write completes, so
          // the receive order — not the processing order — decides freshness.
          final fresh = rxSeq != null
              ? rxSeq > _startProbeRxBaseline
              : _startProbeFallbackArmed &&
                    _deviceInfoPackets > _startProbeFallbackBaseline;
          if (fresh && info != null && info!.recordingKnown) {
            // Only a response that actually carried the recording byte may
            // answer it. A short ACK/truncated frame parses as recording=false
            // by default; treating that as "device idle" would let the App
            // claim a take it does not own.
            probe.complete(info!.recording);
          }
        }
        if (activeDevice != null) lastKnownDevice = activeDevice;
        _scheduleDevicePersist();
        if (!silentAnswer) {
          statusMessage =
              '麦克风 ${info?.battery ?? "—"}% · 充电盒 ${info?.boxBattery ?? "—"}%';
        }
        final hex = info?.rawHex ?? '';
        if (hex.isNotEmpty) {
          logs = [
            'DEVINFO ${hex.length > 120 ? '${hex.substring(0, 120)}…' : hex}',
            ...logs,
          ].take(80).toList();
        }
      } else if (p.cmdId == RxCmd.batteryId && p.payload.length >= 2) {
        stateTouched = true;
        // Convert D3200's 0–9 battery buckets to display percentages.
        final micRaw = p.payload[0] & 0xFF;
        final boxRaw = p.payload[1] & 0xFF;
        final mic = DeviceInfoModel.batteryRemaining(micRaw) ?? 0;
        final box = DeviceInfoModel.batteryRemaining(boxRaw) ?? 0;
        info = (info ?? DeviceInfoModel()).copyWith(
          battery: mic,
          boxBattery: box,
        );
        _infoDeviceId = _currentDeviceId;
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
        _observeBatteryPercent(
          DeviceInfoModel.batteryRemaining(micRaw),
          _currentDeviceId,
        );
        statusMessage = '麦克风 $mic% · 充电盒 $box%';
        logs = [
          'BATT mic=$mic% (raw $micRaw) box=$box% (raw $boxRaw)',
          ...logs,
        ].take(80).toList();
        debugPrint('[Battery] mic=$mic% raw=$micRaw box=$box% raw=$boxRaw');
      } else if (p.cmdId == RxCmd.chargingId && p.payload.length >= 2) {
        stateTouched = true;
        final micChg = (p.payload[0] & 0xFF) == 1;
        final boxChg = (p.payload[1] & 0xFF) == 1;
        info = (info ?? DeviceInfoModel()).copyWith(
          charging: micChg,
          boxCharging: boxChg,
        );
        _infoDeviceId = _currentDeviceId;
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
        statusMessage = micChg || boxChg ? '充电中…' : '未充电';
        // Charging transitions often don't include % — refresh full device info.
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 400),
            () => refreshInfo(silent: true),
          ),
        );
      } else if (p.cmdId == RxCmd.resetId) {
        stateTouched = true;
        _handleDeviceActionAck(_DeviceActionKind.reset, p.isSuccess);
      } else if (p.cmdId == RxCmd.syncTimeId) {
        stateTouched = true;
        _handleDeviceActionAck(_DeviceActionKind.syncTime, p.isSuccess);
      }
    }

    // File list (newest first — fileId is a unix timestamp for D3200).
    final isFileList =
        (p.cmdType == RxCmd.transportType ||
            p.cmdType == RxCmd.transportTypeAlt) &&
        p.cmdId == RxCmd.fileListId;
    if (isFileList && p.isRejected) {
      final run = _activeFileListRun;
      // A stale single-page (1A/0E) refusal is not evidence about the
      // generation that is currently being confirmed.
      final staleSinglePage =
          p.cmdType == RxCmd.transportType &&
          (run != null || _deviceDeleteConfirmationActive);
      if (!staleSinglePage) {
        stateTouched = true;
        if (run == null || run.publish) {
          statusMessage = '设备拒绝了录音列表请求';
          errorMessage = '设备拒绝了录音列表请求，当前固件可能需要官方 App 授权';
        }
        _finishFileListRun(run, _FileListResult.rejected, suspect: true);
        if (run == null) notifyListeners();
      }
    } else if (p.cmdType == RxCmd.transportType &&
        p.cmdId == RxCmd.fileListId) {
      // 1A/0E is a single-page response that belongs to no generation. While a
      // generation is running or a manual delete is being confirmed it must
      // not overwrite `files`: a stale page is not delete evidence.
      //
      // It also never updates `_lastFreshInventory`: the frame carries no
      // request time, so it cannot prove the inventory postdates a candidate's
      // `done`. The pre-start drain therefore only holds on this path. For the
      // same reason this generation-less page never prunes the cancellation
      // suppression: it may be one page of a larger list.
      if (_activeFileListRun == null && !_deviceDeleteConfirmationActive) {
        stateTouched = true;
        final list = OfflineFileList.parse(p.payload);
        files = _sortFilesNewestFirst(list.files);
        statusMessage = '${files.length} 条录音';
        _kickRealtimeFromFileList(list);
        _scheduleAutoTransferMissing();
        _reschedulePendingDeviceDeletes();
      }
    }
    if (!p.isRejected &&
        p.cmdType == RxCmd.transportTypeAlt &&
        p.cmdId == RxCmd.fileListId) {
      // A page changes state only when it belongs to an open request generation
      // whose write already landed; anything else is a late tail that
      // `_handleFileListPage` drops without touching state.
      final run = _activeFileListRun;
      final acceptsPage = run != null && !run.done && run.firstWriteDone;
      final list = OfflineFileList.parse(p.payload, withEndTime: true);
      _handleFileListPage(list);
      if (acceptsPage) stateTouched = true;
    }

    // 1A06 — new file while recording (Feishu: always status=recording + fileId LE @payload[0]).
    if (p.cmdType == RxCmd.transportType && p.cmdId == RxCmd.recordStatusId) {
      if (p.payload.length >= 4) {
        final fileId = readU32Le(p.payload, 0);
        if (fileId > 0) {
          stateTouched = true;
          _applyRecordStatus(1, fileId: fileId, source: '1A06', rxSeq: p.rxSeq);
        }
      }
    }

    // Delete
    if (p.cmdType == RxCmd.transportType && p.cmdId == RxCmd.deleteId) {
      stateTouched = true;
      final waiter = _deviceDeleteAckWaiter;
      final armed = _deviceDeleteAckArmedElapsed;
      _lastDeleteAckElapsed = _deleteClock.elapsed;
      if (waiter != null &&
          !waiter.isCompleted &&
          (armed == null || _deleteClock.elapsed >= armed)) {
        waiter.complete(p.isSuccess ? _DeleteAck.ok : _DeleteAck.rejected);
      }
      // During a manual delete the flow owns the messaging: a generic
      // "文件已删除" must not appear before the list confirms it.
      if (!_deviceDeleteConfirmationActive) {
        statusMessage = p.isSuccess ? '文件已删除' : '删除失败';
        if (p.isSuccess) unawaited(listFiles());
      }
    }

    // 0x18/0x82 — Feishu onReceiveAudioStatusChanged (not cmdId 6 path):
    // payload[0]: 0=stop, 1=resume/record, 2=pause.
    // Observed stop status on firmware 04.92:
    //   00 01 <duration u32 LE> 00 00 00 00
    if (p.cmdType == RxCmd.audioType && p.cmdId == RxCmd.audioControlId) {
      if (p.payload.isNotEmpty) {
        final status = p.payload[0] & 0xFF;
        final durationSec = status == 0
            ? parseRecordStopDurationSec(p.payload)
            : null;
        // Only apply known statuses; ignore empty ACKs without a status byte meaning.
        if (status == 0 || status == 1 || status == 2) {
          stateTouched = true;
          _applyRecordStatus(
            status,
            durationSec: durationSec,
            source: '0x18/0x82',
          );
        }
      }
    }

    // Device info recording bit (0/1/2; we store bool as status==1 only).
    // Always sync UI so hardware mic-off clears the sticky 「录音中」 pill, but
    // only from a frame that actually carried the recording byte: a short ACK
    // parses as `false` and must not look like a hardware stop.
    if (p.cmdType == RxCmd.deviceInfoType &&
        p.cmdId == RxCmd.deviceInfoId &&
        info?.recordingKnown == true &&
        !staleDeviceInfo) {
      stateTouched = true;
      final deviceRecording = info?.recording == true;
      // A fresh "not recording" answer is proof this device no longer holds the
      // previous App take, so the next start may probe normally again.
      if (!deviceRecording) _clearDeviceTakeMayBeOpenForCurrentDevice();
      if (deviceRecording != recording) {
        _applyRecordStatus(deviceRecording ? 1 : 0, source: 'device_info');
      } else if (deviceRecording &&
          !realtimeState.active &&
          !isWifiExportSession) {
        unawaited(_maybeStartAutoRealtime(reason: 'device_info_recording'));
      }
    }

    // Binding — Feishu BindingMessageDispatch:
    //  0x87 = bind/unbind command result (successFlag low nibble of status)
    //  0x88 = device confirm after bind (not used for unbind)
    if (p.cmdType == RxCmd.bindType) {
      if (p.cmdId == RxCmd.bindResultId) {
        stateTouched = true;
        final ok = p.isSuccess;
        // A lone FF payload under a success status byte is the 03.56+ answer
        // whose meaning is not captured: `ok` stays false so `bound` never
        // flips on it, but the user must read 「结果未确认」, not 「失败」.
        final unconfirmed = p.isRejected && p.successFlag == 1;
        if (_pendingBindRequest == false) {
          // Unbind ACK
          if (ok) {
            bound = false;
            statusMessage = '已解绑（可重新扫描连接）';
            _scheduleDevicePersist();
            // Match Feishu: drop link after successful unbind — but never
            // force a disconnect mid-take. The status above stays visible; the
            // user disconnects after ending the recording.
            unawaited(
              Future<void>.delayed(const Duration(milliseconds: 400), () async {
                if (_disposed) return;
                if (recording || recordingPaused) {
                  notifyListeners();
                  return;
                }
                await forceDisconnect();
              }),
            );
          } else if (unconfirmed) {
            statusMessage = '解绑结果未确认';
            errorMessage = FirmwareCompat.appendClause(
              '解绑结果未确认，请重新连接后确认设备状态',
              _firmwareClauseFor(),
            );
          } else {
            statusMessage = '解绑失败';
            errorMessage = FirmwareCompat.appendClause(
              '解绑失败，请重新连接后重试',
              _firmwareClauseFor(),
            );
          }
        } else {
          // Bind ACK (or unknown — treat as bind)
          if (ok) {
            bound = true;
            if (activeDevice != null) lastKnownDevice = activeDevice;
            _scheduleDevicePersist();
            statusMessage = '正在绑定…';
            _schedulePostBindFileRefresh();
          } else if (unconfirmed) {
            statusMessage = '绑定结果未确认';
            errorMessage = FirmwareCompat.appendClause(
              '绑定结果未确认，请重新连接后确认绑定状态',
              _firmwareClauseFor(),
            );
          } else {
            statusMessage = '绑定失败';
            errorMessage = FirmwareCompat.appendClause(
              '绑定失败，请重新连接后重试',
              _firmwareClauseFor(),
            );
          }
        }
      } else if (p.cmdId == RxCmd.bindConfirmId) {
        stateTouched = true;
        final unconfirmed = p.isRejected && p.successFlag == 1;
        if (p.isSuccess) {
          bound = true;
          if (activeDevice != null) lastKnownDevice = activeDevice;
          _scheduleDevicePersist();
          statusMessage = '已绑定';
          _schedulePostBindFileRefresh();
        } else if (unconfirmed) {
          statusMessage = '绑定确认结果未确认';
          errorMessage = FirmwareCompat.appendClause(
            '绑定确认结果未确认，请重新连接后确认绑定状态',
            _firmwareClauseFor(),
          );
        } else {
          statusMessage = '绑定确认失败';
          errorMessage = FirmwareCompat.appendClause(
            '绑定失败，请重新连接后重试',
            _firmwareClauseFor(),
          );
        }
      }
    }

    // Encrypt handshake RX (type 0x2E id 0x01)
    if (p.cmdType == RxCmd.encryptType && p.cmdId == RxCmd.encryptHandshakeId) {
      // `_onEncryptResponse` logs the frame and may flip `encryptReady`.
      stateTouched = true;
      _onEncryptResponse(p);
    }

    if (stateTouched) notifyListeners();
  }

  void _onEncryptResponse(DecodedPacket p) {
    // Feishu EncryptMessageDispatch: need full frame ≥ 106
    // device pubkey @9 (65B), shared @74 (32B)
    final raw = p.raw;
    logs = [
      'ENCRYPT RX ok=${p.isSuccess} len=${raw.length}',
      ...logs,
    ].take(80).toList();
    final completer = _encryptCompleter;
    if (completer == null || completer.isCompleted) return;
    // A reply from a dead/previous link must not complete a newer handshake or
    // recreate session state after teardown.
    if (_encryptHandshakeEpoch != _connectAttemptEpoch ||
        !connected ||
        !_ble.isConnected) {
      return;
    }
    if (raw.length < 106) {
      completer.complete(false);
      return;
    }
    final devPub = Uint8List.fromList(raw.sublist(9, 74));
    final devShared = Uint8List.fromList(raw.sublist(74, 106));
    final ok = _crypto.completeHandshake(
      devicePublicKey: devPub,
      deviceSharedKey: devShared,
    );
    if (!identical(_encryptCompleter, completer) ||
        completer.isCompleted ||
        _encryptHandshakeEpoch != _connectAttemptEpoch) {
      return;
    }
    encryptReady = ok;
    completer.complete(ok);
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    // Best effort only: the callback is guaranteed, the BLE `0x18/82 00` is
    // not (the wire may be disposed below before an async write completes).
    _selfTest.bestEffortStopBeforeDispose();
    _disposed = true;
    final flushSettled = _deviceDeleteFlushSettled;
    _deviceDeleteFlushSettled = null;
    if (flushSettled != null && !flushSettled.isCompleted) {
      flushSettled.complete();
    }
    _discardStartAckGate(tornDown: true);
    _clearAppDeviceTakeOpen();
    _pausedAppTakeMemo = null;
    // A late connect-chain or handshake continuation must not touch disposed
    // state either.
    _connectAttemptEpoch++;
    // Any playback load still in flight is superseded by the dispose; its
    // continuations must not write the (now disposed) UI state.
    _playbackGeneration++;
    _asr.health.removeListener(_onAsrHealthChanged);
    _finishFileListRun(_activeFileListRun, _FileListResult.disconnected);
    final deleteWaiter = _deviceDeleteAckWaiter;
    if (deleteWaiter != null && !deleteWaiter.isCompleted) {
      deleteWaiter.complete(_DeleteAck.aborted);
    }
    _deviceDeleteAckWaiter = null;
    _deviceDeleteAckArmedElapsed = null;
    _postBindFileRefreshTimer?.cancel();
    _localStorageRefreshTimer?.cancel();
    _resetRealtimeNotifyThrottle();
    _resetWifiProgressThrottle();
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteFlushTimer?.cancel();
    _pauseClaimTimer?.cancel();
    _pauseClaimTimer = null;
    _pauseClaimBytes = 0;
    _deviceDeleteDirty = false;
    _clearDeviceDeleteStatuses();
    _silentDeviceInfoAwaiting = false;
    _wifiResumePlan = null;
    _pendingExportTargets = [];
    _wifiResumeTransferRunning = false;
    _wifiResumeTransferRun = null;
    _wifiContinuePendingRun = null;
    _wifiContinueBusyRun = null;
    _wifiContinueHandshake = null;
    _wifiPrepareToken = null;
    _wifiExportRun++;
    _wifiOutcomeEpoch++;
    _hasPendingWifiExport = false;
    _liveStoragePath = null;
    _liveStorageLength = null;
    _localExportBytesPaths = null;
    // Nothing scheduled may write after dispose; the queue drops the pending
    // snapshot and only lets an already-started file write finish.
    unawaited(_devicePersist.close());
    _blePull.cancel();
    // Nothing queued may outlive the controller; a late platform write on the
    // disposed link is ignored by the arbiter.
    _liveStartGeneration++;
    _liveStartQueuedFileId = null;
    _liveStartQueuedToken = null;
    _liveStartInFlightFileId = null;
    _liveStartInFlightToken = null;
    _pullTransportGeneration++;
    _wire.dispose();
    final probe = _startProbe;
    if (probe != null && !probe.isCompleted) probe.complete(null);
    _fileListPageTimeout?.cancel();
    _fileListRunTimeout?.cancel();
    _finishRecordingShortcut();
    _recordingShortcutStarting = false;
    _activeConnectAttemptEpoch = null;
    _scanTimeoutTimer?.cancel();
    _boundReconnectTimer?.cancel();
    _clearQueuedStart();
    _deviceColdKickArm = null;
    _coldTakePreStartToken = null;
    _coldTakePreStartLedger = const <int>{};
    _lastStoppedPreStartIds = const <int>{};
    _clearAttemptBackgroundSink();
    _clearAppStopWait();
    _lastStoppedFileId = null;
    _takeStatusNamedToken = null;
    _takeStatusNamedFileId = null;
    _takeLiveEvidenceEpoch = -1;
    _startCancelNoticeTimer?.cancel();
    _startCancelNoticeTimer = null;
    _stopBatteryPoll();
    for (final s in _subs) {
      s.cancel();
    }
    // After the subscriptions are cancelled (and `_disposed` guards late
    // writes), the narrow transport signal has no listeners left.
    _playbackPosition.dispose();
    _localTranscription.dispose();
    // Both narrow notifiers go after `_subs` are cancelled, so a late state
    // edge cannot write into a disposed notifier. The runner first: it removes
    // its meter listener before the meter itself is disposed.
    _selfTest.dispose();
    _liveLevelMeter.dispose();
    _pcmTapDecoder.dispose();
    unawaited(_pcmTap.dispose());
    unawaited(_player.dispose());
    unawaited(_realtime.dispose());
    unawaited(_takeIdentity.close());
    _wifi.dispose();
    // Stops the 5 s default-input poll; a live timer would keep the process
    // (and widget tests) alive after the controller is gone.
    _audioInputService.dispose();
    _ble.dispose();
    super.dispose();
  }
}

/// One microphone take's navigation identity and finalize state.
///
/// Transcripts are historical/read-only, so a session no longer carries any
/// speech configuration or draft text.
class _RecordingSession {
  _RecordingSession(this.id);
  final String id;
  int? fileId;
  String? path;
  bool paused = false;
  bool finalizing = false;
}

/// Ownership token for one microphone take the App started itself.
///
/// `paused` / `interrupted` are one-way: once a take was paused or the link
/// dropped, its device file is never treated as one uninterrupted App take.
class _AppTake {
  _AppTake({
    required this.startedAt,
    required this.preStartIds,
    required this.token,
  });

  /// Local clock at App start (before the idle probe).
  final DateTime startedAt;

  /// Device file ids that already existed before the App sent start.
  final Set<int> preStartIds;

  /// Identity of this take for the realtime stream and delete attribution.
  ///
  /// A realtime final may only queue a delete candidate (or end this token)
  /// while its `takeToken` equals this value.
  final int token;

  /// Pinned to the first live file seen for this take (§2.3); null until the
  /// realtime stream becomes active with a plausible fileId.
  int? fileId;

  /// The file id the device announced through `1A06` after this App's start.
  ///
  /// A device that left the previous take open can resume that pre-start file
  /// before the realtime transport switches to the file this start created.
  /// The announcement is the proof that the *next* plausible file belongs to
  /// this App take, so a background resume must not retire the token.
  int? announcedFileId;

  /// The device streamed a pre-start/older file for this take (a resume of a
  /// file left open by the previous session). Once seen, only the announced
  /// file may bind the take; do not fall back to "first plausible live file".
  bool sawBackgroundFile = false;

  bool appStopRequested = false;
  bool paused = false;
  bool interrupted = false;

  /// The post-start `1A06` named an id that existed before the App start. The
  /// id may have been reused: the take follows it live but never deletes or
  /// resumes it.
  bool fileIdWasPreExisting = false;

  /// Pre-start ids named by a post-start `1A06`. Kept separately because they
  /// do not consume [announcedFileId] (a real new file's announcement may
  /// still follow).
  final Set<int> preExistingAnnouncedIds = <int>{};

  /// The take identity could not be proven. Such a mirror is never delete
  /// proof even when every byte check passes.
  bool identityUnproven = false;
}

/// The next live start for this take/file continues an existing export.
///
/// Recorded by [RecorderController.resumeRecord] when the explicit resume
/// cannot re-arm the still-open stream inside 2 s (long pause). It is consumed
/// by the first matching live start and cleared by stop/start/disconnect so a
/// new take can never inherit resume semantics.
class _ResumeHint {
  const _ResumeHint({required this.takeToken, required this.fileId});

  final int? takeToken;
  final int? fileId;
}

/// One record-status frame deferred while an App start/resume `01` is in flight.
class _DeferredRecordStatus {
  const _DeferredRecordStatus({
    required this.status,
    required this.source,
    required this.isResume,
    this.fileId,
    this.durationSec,
    this.rxSeq,
  });

  final int status;
  final int? fileId;
  final int? durationSec;
  final String source;
  final bool isResume;
  final int? rxSeq;
}

/// Acknowledge gate for an in-flight App `0x18/82 01` write.
class _StartAckGate {
  _StartAckGate({
    required this.isResume,
    required this.generation,
    required this.deviceId,
  });

  final bool isResume;
  final int generation;
  final String? deviceId;
  final List<_DeferredRecordStatus> deferred = <_DeferredRecordStatus>[];
  bool tombstoned = false;

  /// True once the frame became the platform write, so a link drop while the
  /// write future is pending still leaves it possibly delivered.
  bool wireStarted = false;

  /// True when the passive link drop discarded this gate.
  bool linkDropped = false;

  /// True when an explicit teardown (forceDisconnect/unbind/dispose) discarded
  /// this gate; a late write may not re-arm the stop latch after that.
  bool tornDown = false;
}

/// One recorded delete decision plus the recorder it belongs to.
///
/// File ids are only unique per device, so the owner is stored next to the
/// status and re-checked by [RecorderController.deviceDeleteStatusForFileId].
class _DeviceDeleteStatusEntry {
  _DeviceDeleteStatusEntry({
    required this.deviceId,
    required this.status,
    this.facts,
    this.finalizedAtElapsed,
    this.takeToken,
    this.exactPath,
  });

  final String? deviceId;
  final DeviceDeleteStatus status;

  /// Whole decision snapshot backing a same-process recheck. All four fields
  /// are only stored together; any missing field leaves all of them null.
  final DeviceDeleteFacts? facts;
  final Duration? finalizedAtElapsed;
  final int? takeToken;
  final String? exactPath;
}

/// A device file whose live mirror is only missing the device's finalize tail.
///
/// Holds no delete intent of its own: it records which file to re-check after
/// the background pull, and the exact realtime `.opus` path the delete
/// candidate must point at. `manifestBytes` pins the size that was current
/// when the claim was created so an unrelated later file with the same id
/// cannot inherit it. `deviceId` pins the recorder that produced the claim:
/// file ids are only unique per device, so the same id on another recorder is
/// a different take and must never satisfy (or be deleted by) this claim.
class _OfflineDeleteClaim {
  _OfflineDeleteClaim({
    required this.deviceId,
    required this.fileId,
    required this.opusPath,
    required this.manifestBytes,
    this.takeToken = 0,
    String? exactPath,
  }) : exactPath = exactPath ?? opusPath;

  final String? deviceId;
  final int fileId;
  final String opusPath;
  final int manifestBytes;

  /// App take token that produced this claim. A later take with the same file
  /// id must never inherit the delete intent.
  final int takeToken;

  /// Exact realtime export path the claim was created for.
  final String exactPath;
}

/// Immutable disk facts for one local export path.
///
/// This is deliberately not a cached answer: [RecorderController] recomputes
/// completeness from these facts and the current device manifest every time.
/// [wavDurationMs] is null for non-WAV paths and for unreadable headers.
class _LocalFileFacts {
  const _LocalFileFacts({
    required this.length,
    required this.mtimeUs,
    required this.mtimeMs,
    required this.wavDurationMs,
    required this.wavHeaderReadAt,
  });

  final int length;
  final int mtimeUs;
  final int mtimeMs;
  final int? wavDurationMs;
  final DateTime wavHeaderReadAt;
}

class _LocalDirEntry {
  const _LocalDirEntry({
    required this.isFile,
    required this.length,
    required this.mtimeUs,
  });

  final bool isFile;
  final int length;
  final int mtimeUs;
}

class _LocalDirSnapshot {
  const _LocalDirSnapshot({
    required this.modifiedUs,
    required this.changedUs,
    required this.entries,
    required this.lastDirStatGeneration,
  });

  final int modifiedUs;
  final int changedUs;
  final Map<String, _LocalDirEntry> entries;
  final int lastDirStatGeneration;
}

/// A device file the App may delete once every guard has been re-checked.
class _DeleteCandidate {
  _DeleteCandidate({
    required this.deviceId,
    required this.fileId,
    required this.opusPath,
    required this.bytesReceived,
    required this.sequenceGaps,
    required this.resumedSession,
    required this.integritySuspect,
    required this.finalizedAtElapsed,
    this.takeToken = 0,
    String? exactPath,
    this.identityUnproven = false,
    this.fileIdWasPreExisting = false,
    this.forceProbe = false,
  }) : exactPath = exactPath ?? opusPath;

  /// Recorder that produced this candidate. The delete write only carries the
  /// file id, so a candidate must never be replayed on another device.
  final String? deviceId;
  final int fileId;
  final String opusPath;

  /// App take token that produced this candidate; `1A/10` is refused unless
  /// the journal still names it as the finalized owner of [exactPath].
  final int takeToken;

  /// Exact local export path the candidate was verified against.
  final String exactPath;

  final bool identityUnproven;
  final bool fileIdWasPreExisting;
  final int bytesReceived;
  final int sequenceGaps;
  final bool resumedSession;

  /// Monotonic time this delete intent was created (the realtime `done`, or
  /// the verified offline completion of its finalize tail).
  ///
  /// The pre-start drain only trusts a manifest byte count observed by an
  /// inventory generation that started *after* this instant: an older
  /// generation may describe the file before the device finalized it, or a
  /// different take that reused the id.
  final Duration finalizedAtElapsed;

  /// The session that produced the local copy could not prove it is one
  /// contiguous take. Carried into every pre-delete facts snapshot: a
  /// suspicious local mirror is never proof that the device file is safe to
  /// delete, even if its length currently matches the manifest.
  final bool integritySuspect;

  /// Set by a recheck whose candidate comes from a kept decision snapshot so
  /// the probe gate runs again even when the failure memory still names the
  /// unchanged file.
  final bool forceProbe;

  /// This candidate's `1A/10` write completed.
  ///
  /// Deliberately separate from "deleted": a completed write (even one whose
  /// ACK timed out) is not evidence that the device removed the file. Only a
  /// fresh inventory can clear the candidate and the row.
  bool deleteWritten = false;

  /// Completion time of [deleteWritten]'s write; the confirmation list must
  /// start after it.
  Duration? writeCompletedElapsed;

  /// Consecutive complete, empty inventories seen for this candidate. An
  /// empty list is weaker evidence than a non-empty list omitting the id.
  int emptyListConfirmations = 0;
}

/// Result of one item in the manual BLE download core.
enum _BleDownloadResult {
  downloaded,
  skipped,
  disconnected,
  recordingInUse,
  cancelled,
  failed,
}

/// Result of one `1A/10` delete write.
enum _DeleteAckStatus { ok, rejected, timeout, aborted }

/// Evidence from a fresh inventory after an auto-delete `1A/10` write.
///
/// A completed write is not a deletion. The candidate is only cleared when a
/// list that started after the write finally omits it (or two consecutive
/// complete empty lists prove the device really has nothing left).
enum _AutoDeleteEvidence { confirmed, present, unusable, retryList }

/// One `1A/10` acknowledgement. The packet carries no fileId, so the serial
/// lock guarantees there is at most one manual waiter at a time.
class _DeleteAck {
  const _DeleteAck(this.status);

  static const ok = _DeleteAck(_DeleteAckStatus.ok);
  static const rejected = _DeleteAck(_DeleteAckStatus.rejected);
  static const timeout = _DeleteAck(_DeleteAckStatus.timeout);
  static const aborted = _DeleteAck(_DeleteAckStatus.aborted);

  final _DeleteAckStatus status;
}

class _DeleteWriteResult {
  const _DeleteWriteResult({
    required this.ack,
    required this.writeCompletedElapsed,
  });

  final Future<_DeleteAck> ack;
  final Duration writeCompletedElapsed;
}

enum _DeviceActionKind { reset, syncTime }

/// One reset/sync command waiting for an id-only ACK.
class _PendingDeviceAction {
  const _PendingDeviceAction({
    required this.kind,
    required this.deviceId,
    required this.epoch,
    required this.startedAt,
    required this.allowDrop,
  });

  final _DeviceActionKind kind;
  final String? deviceId;
  final int epoch;
  final Duration startedAt;

  /// Reset may reboot the device and drop BLE before the ACK is delivered.
  final bool allowDrop;
}

enum _FileListResult {
  complete,
  incomplete,
  timeout,
  rejected,
  disconnected,
  writeFailed,
  skipped,
}

/// Snapshot of one device-inventory generation. The delete confirmation uses
/// [startedAtElapsed] (not a debug assert) to reject a list that predates its
/// own write.
class _FileListSnapshot {
  const _FileListSnapshot({
    required this.result,
    required this.files,
    required this.generation,
    required this.startedAtElapsed,
    required this.suspect,
  });

  final _FileListResult result;
  final List<OfflineFileEntry> files;
  final int generation;
  final Duration startedAtElapsed;
  final bool suspect;
}

/// A complete inventory generation stamped with the recorder and link that
/// issued it.
///
/// Only this form is evidence of a device file manifest for the pre-start
/// delete drain: the generation must have started after the candidate's
/// `done`, on the same device and connection epoch. The `1A/0E` single-page
/// path carries no request time, so it never produces one.
class _FreshInventory {
  const _FreshInventory({
    required this.snapshot,
    required this.deviceId,
    required this.connectionEpoch,
  });

  final _FileListSnapshot snapshot;
  final String? deviceId;
  final int connectionEpoch;
}

/// One in-flight 1B/0E inventory request. Only one may be active at a time;
/// pages are applied to the run that requested them.
class _FileListRun {
  _FileListRun({
    required this.generation,
    required this.origin,
    required this.startedAtElapsed,
    required this.requestedAtElapsed,
    required this.publish,
    required this.deviceId,
    required this.connectionEpoch,
    required this.transportEpoch,
    required this.requestedToken,
  });

  final int generation;
  final String origin;

  /// Run creation time (after any generation/quiet wait). It is the execution
  /// boundary for identity/duration observations and the delete/drain evidence
  /// boundary: a fresh manifest must have started after the candidate's `done`.
  final Duration startedAtElapsed;

  /// Time the request was enqueued (before waiting for an older generation and
  /// the quiet window). Kick eligibility uses this, so a request issued before
  /// a new take is not mistaken for one issued after it.
  final Duration requestedAtElapsed;

  /// `false` for `deleteConfirm`: accumulate the snapshot but never touch
  /// `files`, kick realtime or schedule auto-transfer.
  final bool publish;

  /// Recorder and link the request was issued on. A completed page only proves
  /// a manifest for the pre-start drain when both still match: file ids are
  /// per-device and a reconnect may face a different take under the same id.
  final String? deviceId;
  final int connectionEpoch;

  /// Transport generation at request time. A trailer from an older generation
  /// (`status0` of the previous take, or a pre-`01` request) may name the old
  /// current file; it may not supply the new take's identity/duration.
  final int transportEpoch;

  /// Current take token at request time. A page delivered after a new take was
  /// minted belongs to the old take and may not rewrite the new one.
  final int? requestedToken;
  final Map<int, OfflineFileEntry> pages = {};
  int page = 0;
  OfflineFileList? lastList;
  int? currentTransportTimestamp;
  bool suspect = false;
  bool done = false;

  /// True once the page-0 request write completed (or failed). Pages arriving
  /// before that belong to an older generation and are dropped.
  bool firstWriteDone = false;
  final Completer<_FileListSnapshot> completer = Completer<_FileListSnapshot>();
  Future<void> firstWrite = Future<void>.value();
}

/// One-shot record of the device-key cold start whose `autoRealtime`
/// inventory may supply the first file id.
///
/// It binds that fallback to one token, one request time, one plausible
/// device file-id timestamp and the ids that already existed before the take
/// (or belonged to the App take it replaced). It is never identity/duration
/// evidence and never changes [_takeBoundAtElapsed].
class _DeviceColdKickArm {
  const _DeviceColdKickArm({
    required this.token,
    required this.owner,
    required this.armedAt,
    required this.takeStartedAt,
    this.preStartIds = const <int>{},
  });

  final int token;
  final TakeOwner owner;
  final Duration armedAt;
  final DateTime takeStartedAt;

  /// File ids that may never be this take's first live file.
  ///
  /// They are either the pre-start inventory of an App start, or the file of
  /// the App take a device-boundary status-1 frame replaced. The RTC time gate
  /// alone cannot reject them because a just-finished file is often still
  /// within the device-clock tolerance.
  final Set<int> preStartIds;
}

/// Production bridge from the export service's [WifiAutoJoiner] seam to the
/// platform Wi-Fi network service.
class _PlatformWifiAutoJoiner implements WifiAutoJoiner {
  const _PlatformWifiAutoJoiner([
    this._joinHiddenSource,
    this._restorePreviousSource,
  ]);

  final Future<WifiJoinResult> Function({
    required String ssid,
    required String password,
  })? _joinHiddenSource;
  final Future<WifiRestoreResult> Function()? _restorePreviousSource;

  @override
  Future<bool> get canAutoJoin async {
    try {
      return await WifiNetworkService.instance.canAutoJoin;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
  }) async {
    try {
      final source = _joinHiddenSource;
      final result = source == null
          ? await WifiNetworkService.instance.joinHidden(
              ssid: ssid,
              password: password,
            )
          : await source(ssid: ssid, password: password);
      switch (result) {
        case WifiJoinResult.joined:
          return WifiAutoJoinStatus.joined;
        case WifiJoinResult.notCapable:
          return WifiAutoJoinStatus.notCapable;
        case WifiJoinResult.permissionDenied:
          return WifiAutoJoinStatus.permissionDenied;
        case WifiJoinResult.failed:
          return WifiAutoJoinStatus.failed;
      }
    } catch (error) {
      debugPrint('[Wifi] join adapter failed: ${error.runtimeType}');
      return WifiAutoJoinStatus.failed;
    }
  }

  @override
  Future<void> restorePrevious() async {
    try {
      final source = _restorePreviousSource;
      final result = source == null
          ? await WifiNetworkService.instance.restorePrevious()
          : await source();
      if (result != WifiRestoreResult.restored &&
          result != WifiRestoreResult.noPreviousNetwork) {
        debugPrint('[Wifi] restore result: ${result.name}');
      }
    } catch (error) {
      debugPrint('[Wifi] restore adapter failed: ${error.runtimeType}');
    }
  }
}

/// Test seam exposing the production auto-join adapter with injectable
/// platform outcomes; production injection always uses the singleton-backed
/// const constructor.
@visibleForTesting
WifiAutoJoiner platformWifiAutoJoinerForTesting({
  Future<WifiJoinResult> Function({
    required String ssid,
    required String password,
  })? joinHidden,
  Future<WifiRestoreResult> Function()? restorePrevious,
}) => _PlatformWifiAutoJoiner(joinHidden, restorePrevious);
