import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart' show ThemeMode;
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
import '../l10n/app_l10n.dart';
import '../l10n/app_messages.dart';
import '../platform/app_log.dart';
import '../platform/app_paths.dart';
import '../platform/asr_config.dart';
import '../platform/asr_destination.dart';
import '../platform/asr_local_transcription.dart';
import '../platform/asr_profile.dart';
import '../platform/asr_provider_adapter.dart';
import '../platform/asr_provider_registry.dart';
import '../platform/asr_secret_bundle.dart';
import '../platform/asr_service.dart';
import '../platform/asr_transport.dart';
import '../platform/audio_input_service.dart';
import '../platform/background_sync_service.dart';
import '../platform/bridge_health.dart';
import '../platform/bridge_service.dart';
import '../platform/login_item_service.dart';
import '../platform/system_notification.dart';
import '../platform/transcription_model_catalog.dart';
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
import 'device_identity.dart';
import 'device_store.dart';
import 'export_catalog.dart';
import 'export_provenance.dart';
import 'latest_write_queue.dart';
import 'local_export_publish.dart';
import 'local_file_fingerprint.dart';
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
import 'wifi_export_outcome.dart';

export 'recording.dart';
export 'device_delete_outcome.dart';

part 'recorder_controller/models.dart';
part 'recorder_controller/settings_platform.dart';
part 'recorder_controller/connection_lifecycle.dart';
part 'recorder_controller/take_identity.dart';
part 'recorder_controller/recording_take.dart';
part 'recorder_controller/recording_live.dart';
part 'recorder_controller/device_delete.dart';
part 'recorder_controller/device_delete_flush.dart';
part 'recorder_controller/device_delete_permit.dart';
part 'recorder_controller/file_transport.dart';
part 'recorder_controller/export_identity.dart';
part 'recorder_controller/local_library.dart';
part 'recorder_controller/local_facts_scan.dart';
part 'recorder_controller/local_wav_cleanup.dart';
part 'recorder_controller/playback_asr.dart';
part 'recorder_controller/transcript_revocation.dart';
part 'recorder_controller/transcription_authorization.dart';
part 'recorder_controller/wifi_export.dart';

/// Structured snapshot of [RecorderController.statusMessage] for rollback.
typedef _StatusSnapshot = ({
  UserMessage? source,
  StatusKind? kind,
  String? text,
});

/// Structured snapshot of [RecorderController.errorMessage] for rollback.
typedef _ErrorSnapshot = ({UserMessage? source, String? text});

/// Preserved mid-take transcript snapshot retained across ASR stop/switch.
typedef _PreservedTakeTranscript = ({
  String text,
  List<TranscriptSegment>? segments,
  int lastEndMs,
  int? fileId,
  bool resultPartial,
});

/// Prefix armed when a new live ASR session attaches to an in-progress take
/// that already accumulated text earlier in the same take.
typedef _AsrResumePrefix = ({
  String text,
  List<TranscriptSegment>? segments,
  int offsetMs,
  bool resultPartial,
});

/// Pending ASR final tracked after a take's transport ends, including any
/// partial text/segments captured before `_clearLivePartial` cleared the UI.
typedef _PendingAsrFinalEntry = ({
  int? fileId,
  String? path,
  String? sessionId,
  String text,
  List<TranscriptSegment>? segments,
  String draftText,
  int? elapsedMs,
  bool resultPartial,
});

/// Immutable snapshot of live/pending partial transcripts captured before an
/// asynchronous ASR stop or profile switch.
typedef _AsrStopSnapshot = ({
  ({
    int takeToken,
    int? fileId,
    String text,
    List<TranscriptSegment>? segments,
    String draftText,
    int? elapsedMs,
    bool resultPartial,
  })? live,
  Map<int, _PendingAsrFinalEntry> pending,
});

/// User-facing error for a BLE batch stopped mid-run by [stop].
UserMessage _bleBatchStopFailure(_BleBatchStop stop) => switch (stop) {
  _BleBatchStop.disconnected => M.batchDownloadStoppedDisconnected,
  _BleBatchStop.recordingInUse => M.batchDownloadStoppedRecordingInUse,
};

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
    this.reconnectSerialVerifyTimeout = const Duration(milliseconds: 2500),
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

    /// Upper bound on how long the post-delete storage refresh shows the
    /// updating label before clearing itself. Injectable for tests.
    this.deviceStorageRefreshTimeout = const Duration(seconds: 10),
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

    /// Test seam: awaited by the local-facts reconciliation pass after its
    /// directory scan and before facts are published. Production leaves this
    /// null.
    @visibleForTesting this.localFactsScanHook,

    /// Test seam: replaces the export provenance index. Production owns one
    /// persisted under `Support/AnkerRecorder/export_provenance.json`.
    @visibleForTesting ExportProvenanceIndex? exportProvenance,

    /// Test seam: replaces the app's PCM listener. Production owns one bound
    /// to the loopback port the bridge helper connects to; its listener state
    /// gates bridge health and the in-app loopback clients.
    @visibleForTesting PcmTap? pcmTap,

    /// Test seam: replaces the tap PCM decoder used for live frame decoding.
    /// Production leaves this null and decodes live frames at 48 kHz.
    @visibleForTesting OpusPcmDecoder? pcmTapDecoder,
  }) : _ble = ble ?? BleService(),
       _now = clock ?? DateTime.now,
       _player = playbackPlayer ?? AudioPlayer(),
       _pcmTap = pcmTap ?? PcmTap(),
       _pcmTapDecoder =
           pcmTapDecoder ?? OpusPcmDecoder(outputSampleRate: 48000),
       _exportProvenance =
           exportProvenance ?? ExportProvenanceIndex(enabled: loadPersistedState),
       _ownsExportProvenance = exportProvenance == null,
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
        // saved-device refresh and the lastKnown/active sync still run for
        // every batch.
        final sameResults = _sameScanResults(devices, list);
        devices = list;
        // Never auto-claim an advertising bound device when this Mac has no
        // saved bound unit: a stranger's recorder also advertises the bound
        // flag, and an explicitly unbound unit must never be promoted back to
        // `bound = true` from peripheral advertising bits.
        final saved = bound ? lastKnownDevice : null;
        if (saved != null) {
          // A same-MAC rotated advertisement is gated on the same proof as
          // the serial gate: a MAC match alone is not proof of the same unit
          // when a saved serial is armed (`connect()` verifies it before
          // migrating). Learning a MAC on the same raw id is never a
          // rotation, so the serial gate does not apply to it.
          final savedSerial = _savedSerialFor(saved);
          for (final d in list) {
            if (sameRecorderDevice(d, saved)) {
              _rememberKnownMac(saved);
              _rememberKnownMac(d);
              final effective = _withRememberedMac(d);
              _rememberKnownMac(effective);
              final rotated = d.id != saved.id;
              final macLearned =
                  normalizeMacAddress(saved.macAddress) == null &&
                  normalizeMacAddress(effective.macAddress) != null;
              if (macLearned || (savedSerial == null && rotated)) {
                _startOwnershipMigration(saved.id, effective);
                _startOwnershipMigration(effective.id, effective);
              }
              // Armed saved serial: an unverified same-MAC rotated
              // advertisement is only an auto-connect candidate. Keep the
              // saved unit as active/lastKnown/info owner so connect()
              // backs up and restores the saved unit (bound_device.json
              // never names the rejected ad); _rememberKnownMac above
              // still maps d.id -> MAC.
              if (!(rotated && savedSerial != null)) {
                if (rotated &&
                    lastKnownInfo != null &&
                    _lastKnownInfoDeviceId == saved.id) {
                  _lastKnownInfoDeviceId = d.id;
                }
                lastKnownDevice = effective;
                // A scan advertisement for the previous device must not
                // steal the active slot while another device is being
                // connected.
                if (!connected &&
                    phase != AppPhase.connecting &&
                    !_ble.isConnecting) {
                  activeDevice = effective;
                  unawaited(_refreshPendingWifiExport());
                }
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
        // While reconnecting a saved unit with a known serial number, keep
        // `connected = false` until a fresh `device_info` passes SN
        // verification inside `connect()`.
        if (!up || !_awaitingReconnectSerialVerification) {
          connected = up;
        }
        if (!up) {
          // A device_info from the old link must never be adopted by the next
          // one, even if its stream event is delivered late.
          _acceptDeviceInfo = false;
          _expectedReconnectSerial = null;
          if (_awaitingReconnectSerialVerification && !_ble.isConnected) {
            _awaitingReconnectSerialVerification = false;
            final verify = _reconnectSerialVerificationCompleter;
            _reconnectSerialVerificationCompleter = null;
            if (verify != null && !verify.isCompleted) verify.complete(false);
          }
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
            _deviceTakeMayBeOpenDevices.add(_currentOwnershipId);
          }
          // The link is gone: a queued frame must never surface on the next
          // connection. Abandon the queue, and invalidate every live-start /
          // pull transport that was waiting on the old wire so a late start
          // (or its 1A/11) cannot open a session on the new one.
          _wire.failAll(StateError(AppL10n.current.onboardConnectLost));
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
          _invalidateControlProof();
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
          final disconnectedToken =
              realtimeState.takeToken ?? _appTake?.token ?? _takeToken;
          final disconnectedFileId =
              realtimeState.fileId ??
              (disconnectedToken != null && disconnectedToken != 0
                  ? _resolveFileIdForTakeToken(disconnectedToken)
                  : null);
          final disconnectedPath =
              realtimeState.path ??
              (disconnectedFileId != null
                  ? localPathsByFileId[disconnectedFileId]
                  : null) ??
              _currentRecording?.path;
          _stopAsrForDisconnectedLink(
            takeToken: disconnectedToken,
            fileId: disconnectedFileId,
            path: disconnectedPath,
          );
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
              _setStatus(M.shortcutNotStarted);
              _setError(M.disconnectedReconnect);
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
          _invalidateControlProof();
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
                      _ownershipIdForRawId(pendingAction.deviceId) !=
                          _currentOwnershipId))) {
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
          if (!_awaitingReconnectSerialVerification) {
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
    // The provenance index starts loading before any scan or transport can
    // ask it whether a local file is owned by the current device.
    _exportProvenanceLoaded = _exportProvenance.load();
    _exportPublisher = LocalExportPublisher(
      index: _exportProvenance,
      onPublished: _onExportPublished,
      resolveDeviceId: _ownershipIdForRawId,
    );
    _wifi =
        wifi ??
        WifiExportService(
          blePackets: _ble.packets,
          bleWrite: _writeStreaming,
          crypto: _crypto,
          autoJoiner: const _PlatformWifiAutoJoiner(),
          reconnectBleForClose: _reconnectBleForHotspotClose,
          onHotspotAttentionChanged: _handleHotspotAttentionChanged,
          publisher: _exportPublisher,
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
      onSessionOpened: _onTapSessionOpened,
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
          publisher: _exportPublisher,
        );
    _subs.add(_wifi.progress.listen(_onWifiProgress));
    _subs.add(_realtime.stateStream.listen(_onRealtimeState));
    // Live-transcription events come from the ASR service, not the BLE link;
    // a flood there can never starve the BLE event loop.
    _subs.add(_asr.events.listen(_handleAsrEvent));
    _asr.health.addListener(_onAsrHealthChanged);
    _wirePlayer();
    final loadIdentity = loadPersistedState || takeIdentityStore != null;
    _settingsReady = !loadIdentity;
    _preferencesReady = !loadPersistedState;
    _takeIdentityLoaded = loadIdentity
        ? _loadTakeIdentity()
        : Future<void>.value();
    _settingsLoaded = loadIdentity
        ? Future.wait<void>([
            if (loadPersistedState) _loadPersistedSettings(),
            _takeIdentityLoaded,
          ]).whenComplete(() => _settingsReady = true)
        : Future<void>.value();
    // The persisted device decides which recorder owns the library, so the
    // local scan waits for it (and for the provenance index) before pruning or
    // adopting anything.
    if (loadPersistedState || persistedDeviceLoader != null) {
      _persistedDeviceLoaded = _loadPersistedDevice();
      unawaited(_persistedDeviceLoaded);
      unawaited(
        _persistedDeviceLoaded
            .then<void>((_) {}, onError: (Object _) {})
            .whenComplete(() {
              _persistedDeviceSettled = true;
              if (!_disposed) unawaited(_refreshPendingWifiExport());
            }),
      );
    } else {
      _persistedDeviceLoaded = Future<void>.value();
      _persistedDeviceSettled = true;
    }
    if (loadPersistedState) {
      unawaited(_settingsLoaded);
      unawaited(_loadLocalExports());
      _transcriptsLoaded = _loadPersistedTranscripts();
    }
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
    _appLocale = s.appLocale;
    _appThemeMode = s.appThemeMode;
    _audioInputService.seedAutoRestoreDefaultInput(s.autoRestoreDefaultInput);
    _wifi.autoJoinHotspot = s.wifiJoinMode == WifiJoinMode.auto;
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
    unawaited(_recoverWifiHotspotSession());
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
    final appLocaleValue = _appLocale;
    final appThemeModeValue = _appThemeMode;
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
        appLocale: appLocaleValue,
        appThemeMode: appThemeModeValue,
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
  UserMessage? get _localMutationBlockedReason {
    final transfer = _transferMutationBlockedReason;
    if (transfer != null) return transfer;
    if (_wavCleanupRunning) return M.wavCleanupRunning;
    return null;
  }

  /// Hard transfer blockers excluding the interruptible background auto
  /// transfer. Entry points that explicitly yield auto-transfer check this
  /// first so default `autoRealtime` does not reject user-initiated actions.
  UserMessage? get _nonAutoTransferMutationBlockedReason {
    if (isExporting ||
        isWifiExportSession ||
        _wifiPrepareToken != null ||
        _wifiContinuePendingRun != null ||
        _wifiContinueBusyRun != null ||
        _wifiResumeTransferRunning ||
        _bleBatchDownloadRunning ||
        downloadingFileId != null) {
      return M.transferBusyRetry;
    }
    return null;
  }

  /// Transfer half of [_localMutationBlockedReason], shared with WAV cleanup's
  /// own re-checks (which run *while* `_wavCleanupRunning` is true and must not
  /// block themselves).
  UserMessage? get _transferMutationBlockedReason {
    final hard = _nonAutoTransferMutationBlockedReason;
    if (hard != null) return hard;
    if (autoTransferActive || activeBleDownloadFileId != null) {
      return M.transferBusyRetry;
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
    // 同一 fileId 的新 take 必须盖住旧 take 的 stored。partial
    // 绝不写 [statusMessage] —— home subtitle 与菜单栏消费该字段，写进去
    // 会把草稿泄入 25-key 快照。
    final liveForCurrent =
        current &&
        _livePartialText.isNotEmpty &&
        _livePartialTakeToken != null &&
        _livePartialTakeToken == currentToken;
    final preservedForCurrent =
        current &&
        !liveForCurrent &&
        currentToken != null
            ? _preservedTakeTranscriptByToken[currentToken]
            : null;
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
    final hasStored = stored != null && stored.isNotEmpty;
    final text = liveForCurrent
        ? _livePartialText
        : staleStored
        ? ''
        : hasStored
        ? stored
        : (preservedForCurrent?.text ?? '');
    List<TranscriptSegment>? storedSegments;
    if (path != null) {
      storedSegments = transcriptSegmentsByPath[path];
    }
    storedSegments ??= id == null ? null : transcriptSegmentsByFileId[id];
    final segments = liveForCurrent
        ? _livePartialSegments
        : staleStored || text.isEmpty
        ? null
        : hasStored
        ? storedSegments
        : preservedForCurrent?.segments;
    final liveDraftText = liveForCurrent && _livePartialDraftText.isNotEmpty
        ? _livePartialDraftText
        : null;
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
        ? AppL10n.current.statusCurrentRecordingTitle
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
          (session?.finalizing ?? false) || _finalizingRecordings.containsKey(key),
      segments: segments,
      liveDraftText: liveDraftText,
      partial: liveForCurrent
          ? _livePartialResultPartial
          : staleStored
          ? false
          : hasStored
          ? (metadata?.partial == true)
          : (preservedForCurrent?.resultPartial ?? false),
      liveTranscriptionIssueKey: id == null
          ? null
          : _liveAsrIssueByFileId[id]?.key,
    );
  }

  bool get fileProcessingBusy => _liveProcessing;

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
      _setStatus(M.recording);
      errorMessage = null;
      notifyListeners();
      return;
    }
    // A paused take is still open on the device: starting another one would
    // create a second take. Point the user at resume/stop instead.
    if (recordingPaused) {
      _failRecordingShortcut(M.pausedResumeOrStop);
      return;
    }
    if (_wifiExportBlocksRecording) {
      _failRecordingShortcut(M.exportingCannotStart);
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
    _setStatus(
      connected ? M.shortcutStarting : M.shortcutPreparingConnection,
    );
    errorMessage = null;
    notifyListeners();

    await _persistedDeviceLoaded;
    if (!_isRecordingShortcutCurrent(requestEpoch)) return;

    if (recording) {
      _finishRecordingShortcut();
      _setStatus(M.recording);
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
      _failRecordingShortcut(M.shortcutTargetChanged);
      return;
    }

    if (connected && _ble.isConnected) {
      if (blocksRecordingControl) {
        _failRecordingShortcut(M.deviceBusyPressAgain);
        return;
      }
      await _runPendingRecordingShortcutIfReady();
      return;
    }

    if (!bound || lastKnownDevice == null) {
      _failRecordingShortcut(M.shortcutNoBoundDevice);
      return;
    }

    _setStatus(M.shortcutConnecting(lastKnownDevice!.displayName));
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
        _failRecordingShortcut(M.shortcutConnectionEnding);
        return;
      }
      _recordingShortcutConnecting = true;
      if (_recordingShortcutConnectEpoch == null) {
        _recordingShortcutConnectEpoch = activeAttemptEpoch;
        _recordingShortcutConnectDeviceId = activeDevice?.id;
        _recordingShortcutConnectDeviceMac = activeDevice?.macAddress;
        if (_recordingShortcutTargetKnown &&
            !_shortcutTargetMatchesClaimedDevice()) {
          _failRecordingShortcut(M.shortcutTargetChanged);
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

  // ── 实时转写（在线 ASR 服务）──────────────────────────────────────────
  //
  // partial 只进这里的私有字段与 [recordingView] 的 text 组装点；绝不写
  // [statusMessage]（home subtitle / 菜单栏 25-key 快照消费该字段）。服务
  // 的死活不进任何录音 gate，transcript 也不产生任何删除证据。

  /// 当前正在展示的实时初稿所属的 App take token（null = 无草稿）。
  int? _livePartialTakeToken;
  String _livePartialText = '';
  List<TranscriptSegment>? _livePartialSegments;
  String _livePartialDraftText = '';

  /// True when the current live partial covers audio the local engine reported
  /// as truncated. Sticky within one take token; reset on a token edge and
  /// when the live partial is cleared.
  bool _livePartialResultPartial = false;

  /// fileId -> the local-engine error that ended its live take without a
  /// transcript, plus the take token that reported it. Shown on the detail
  /// view as a generic saved-recording hint; never part of the menu snapshot.
  /// FIFO-bounded; cleared by a stored final, a successful or kept-existing
  /// offline transcription, a delete revocation, a newer take claiming the id
  /// and the retirement of the stored token.
  final Map<int, ({String key, int token})> _liveAsrIssueByFileId =
      <int, ({String key, int token})>{};
  static const int _liveAsrIssueMaxEntries = 64;

  /// fileId → 写入过 final 的 take token，用于同一 file 暂停续录时的
  /// 前后段拼接判定。只做展示/落库合并，不参与删除决策。
  final Map<int, int> _asrFinalTokenByFileId = {};
  static const int _asrFinalTokenMaxEntries = 64;

  /// fileId → newest take proven to own its current bytes (positive App token
  /// or negative device token; ordering lives in [_asrTokenOrder]).
  ///
  /// Supplements the journal: the stream/1A06 binding records the owner as
  /// soon as a take binds a file, so an earlier take's delayed final cannot
  /// overwrite a reused file even when the journal writes lag behind.
  final Map<int, int> _asrFileOwnerTokenByFileId = {};

  /// fileId → highest take *order* retired when the id was reused for a new
  /// take. Orders are monotonic positive sequence numbers assigned at mint time
  /// (see [_asrOrderOf]); any final whose order is at or below the floor
  /// belongs to the old bytes and is rejected, and later takes have strictly
  /// larger orders regardless of token sign.
  final Map<int, int> _asrFileReuseFloorOrderByFileId = {};

  /// Nonzero take token → monotonic positive order for ASR ownership/final
  /// decisions. Device tokens are negative (`-1, -2, …`) so raw numeric
  /// comparison cannot order App vs device takes; this sequence is independent
  /// of token sign.
  final Map<int, int> _asrTokenOrder = <int, int>{};
  int _asrTokenOrderSeq = 0;
  static const int _asrTokenOrderMaxEntries = 1024;

  /// Tokens whose live ASR session has already been requested in the current
  /// enable epoch (prevents repeated `startTake` calls on every live edge).
  final Set<int> _asrNotifiedTakeTokens = <int>{};

  /// Take tokens whose live ASR session was asked to stop and whose final or
  /// error event has not arrived yet, mapped to the recording identity they
  /// belong to plus any accumulated partial transcript captured at stop time.
  /// Keeps a narrow auto-opened detail page visible until the transcript is
  /// saved, and allows turning ASR off mid-finalization to commit accumulated
  /// text instead of losing it.
  final Map<int, _PendingAsrFinalEntry> _pendingAsrFinals =
      <int, _PendingAsrFinalEntry>{};

  /// Preserved mid-take transcripts keyed by take token so turning ASR off
  /// before a `fileId` arrives or re-enabling ASR mid-take never loses text.
  final Map<int, _PreservedTakeTranscript> _preservedTakeTranscriptByToken =
      <int, _PreservedTakeTranscript>{};

  /// Active resume prefixes for live takes whose ASR session restarted mid-take
  /// (Off -> On or profile switch). Merged with new partials and final events.
  final Map<int, _AsrResumePrefix> _asrResumePrefixByToken =
      <int, _AsrResumePrefix>{};

  /// Take tokens for which a real ASR final event has already been committed.
  /// Prevents a pre-await stop snapshot from overwriting a final that arrived
  /// while a disable/switch write was in flight.
  final Set<int> _asrFinalizedTokens = <int>{};

  /// Take tokens revoked by a successful local delete of their recording.
  /// A revoked token must never write transcript state, claim file ownership
  /// or arm a resume prefix again. FIFO bounded; see
  /// `recorder_controller/transcript_revocation.dart`.
  final Set<int> _revokedAsrTokens = <int>{};
  static const int _revokedAsrTokensMaxEntries = 1024;

  /// Local export paths removed by a successful delete. Path-only transcript
  /// writers (speaker rename, offline commit without a delete sequence) are
  /// refused while the path stays here; a legitimate rewrite removes it.
  final Set<String> _revokedTranscriptPaths = <String>{};
  static const int _revokedTranscriptPathsMaxEntries = 512;

  /// Delete sequence numbers recorded when a path / file id's local export
  /// was deleted. An offline transcription captures the sequence at claim and
  /// is refused when a later delete advanced the path or id sequence.
  final Map<String, int> _transcriptPathDeleteSeq = <String, int>{};
  final Map<int, int> _transcriptIdDeleteSeq = <int, int>{};
  static const int _transcriptDeleteSeqMaxEntries = 512;
  int _transcriptDeleteSeq = 0;

  /// Author of the id-keyed transcript state written for a file id: the take
  /// token for a take write, 0 for a non-take writer (offline transcription),
  /// absent when the author is unknown (loaded from the transcript store).
  /// The delete revoke pass uses it to tell a deleted take's late write from
  /// a same-id survivor's write.
  final Map<int, int> _idTranscriptAuthorTokenByFileId = <int, int>{};

  /// Path the id-keyed author mirrored the same transcript into
  /// (`transcriptsByPath`), when the write had a resolved path.
  final Map<int, String> _idTranscriptAuthorPathByFileId = <int, String>{};

  /// Monotonic write stamp for every id-keyed transcript write and the last
  /// stamp per file id, so the delete revoke pass can tell whether a write
  /// landed after its top-of-call snapshot.
  int _idTranscriptWriteSeq = 0;
  final Map<int, int> _idTranscriptWriteSeqByFileId = <int, int>{};
  static const int _idTranscriptTrackingMaxEntries = 64;

  /// Monotonic write stamp for speaker alias renames and the last stamp per
  /// recording id and path, so a keep-id delete does not roll back a survivor
  /// rename that landed while the delete was in flight.
  int _transcriptAliasWriteSeq = 0;
  final Map<int, int> _transcriptAliasWriteSeqByFileId = <int, int>{};
  final Map<String, int> _transcriptAliasWriteSeqByPath = <String, int>{};
  static const int _transcriptAliasWriteSeqMaxEntries = 512;

  /// Read-only view of the App-take provenance map.
  ///
  /// Local transcription never writes here (no token to prove); tests use this
  /// to assert exactly that.
  @visibleForTesting
  int? asrFinalTokenFor(int fileId) => _asrFinalTokenByFileId[fileId];

  /// Read-only view of the file-ownership map (the newest take proven to own
  /// the id's current bytes).
  @visibleForTesting
  int? asrOwnerTokenFor(int fileId) => _asrFileOwnerTokenByFileId[fileId];

  /// Test-only gate awaited immediately before an export candidate is
  /// unlinked by [deleteLocalExports].
  ///
  /// Tests hold the unlink open to prove that a late ASR write racing the
  /// delete is revoked and cannot resurrect deleted text. It must stay `null`
  /// in production; `kDebugMode` makes it inert otherwise.
  @visibleForTesting
  static Future<void> Function(String path)? debugDeleteBeforeUnlinkGate;

  // ── 本地文件转写（用户显式触发；与实时 take / PcmTap 完全隔离） ──

  /// 对一条已落盘的本地录音做一次事后转写（失败/取消不覆盖旧稿）。
  ///
  /// 守卫按序 fail-closed：退出中 → 已有任务 → 全局本地变更门 → 加密态 →
  /// 编号 → 目标 take 未结束 → 转写库读取失败。守卫通过后**先占位再
  /// await** [AsrService.openLocalTranscription]（Key 读取是异步的，否则
  /// 两次点击会同时通过 `value == null` 的并发守卫），不可用/取消/
  /// 异常统一在 `finally` 释放并补一次结束通知。
  /// Profile mode loads the profile document before the destination snapshot;
  /// the core re-checks `localTranscription.value != null` after that await so
  /// two rapid starts still cannot both claim the single job.
  Future<LocalTranscriptionOutcome> transcribeLocalExport(String path) async {
    if (_disposed) {
      return LocalTranscriptionOutcome.failed(AppL10n.current.errorAppExiting);
    }
    if (_batchTranscriptionRunning || localTranscription.value != null) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorTranscriptionBusy,
      );
    }
    await _ensureTranscriptionProfilesLoaded();
    return _transcribeLocalExportCore(
      path,
      authorization: _transcriptionAuthorization(),
    );
  }

  Future<LocalTranscriptionOutcome> _transcribeLocalExportCore(
    String path, {
    required _TranscriptionAuthorization? authorization,
    bool fromBatch = false,
  }) async {
    if (_disposed) {
      return LocalTranscriptionOutcome.failed(AppL10n.current.errorAppExiting);
    }
    if (localTranscription.value != null) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorTranscriptionBusy,
      );
    }
    if (!fromBatch && _batchTranscriptionRunning) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorTranscriptionBusy,
      );
    }
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      return LocalTranscriptionOutcome.failed(
        mutationBlocked.text(AppL10n.current),
      );
    }
    if (ExportCatalog.isEncryptedRawPath(path)) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.libraryEncryptedCannotTranscribe,
      );
    }
    final fileId = ExportCatalog.fileIdFromPath(path);
    if (fileId == null) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorUnknownRecordingId,
      );
    }
    try {
      _requireFinishedRecording(path);
    } on StateError catch (error) {
      return LocalTranscriptionOutcome.failed(error.message);
    }
    if (_transcriptsLoadFailed) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorTranscriptStoreUnreadable,
      );
    }
    // A new task supersedes any paused batch waiting for a decision.
    _pendingTranscriptionApproval = null;
    // Capture the delete sequence at the synchronous claim: a local delete
    // that records a path/id sequence after this point invalidates the commit.
    final deleteSeqFloor = _transcriptDeleteSeq;
    _localTranscription.value = LocalTranscriptionProgress(
      fileId: fileId,
      path: path,
      starting: true,
    );
    notifyListeners(); // 开始边沿：本任务唯一一次
    var localSecrets = const <String>[];
    _TranscriptionLoss? observedLoss;
    bool cancelRequested() =>
        _disposed || (_localTranscription.value?.cancelling ?? false);
    LocalTranscriptionOutcome cancelledOutcome() => LocalTranscriptionOutcome(
      status: LocalTranscriptionStatus.cancelled,
      message: AppL10n.current.detailTranscribeCancelled,
    );
    // Records the first observed loss; never records while the user is
    // cancelling, so an explicit cancel keeps its cancelled outcome.
    _TranscriptionLoss? lossNow() {
      if (cancelRequested()) return null;
      final loss = _transcriptionLoss(authorization);
      if (loss != null) observedLoss ??= loss;
      return loss;
    }

    LocalTranscriptionOutcome? pausedIfLost() {
      final loss = observedLoss ?? lossNow();
      if (loss == null) return null;
      return _pausedLocalTranscriptionOutcome(
        auth: authorization,
        loss: loss,
        remainingPaths: <String>[path],
      );
    }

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
      if (cancelRequested()) return cancelledOutcome();
      if (_transcriptsLoadFailed) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorTranscriptStoreUnreadable,
        );
      }
      // (i) A destination change before opening sends nothing at all.
      final preOpenLoss = pausedIfLost();
      if (preOpenLoss != null) return preOpenLoss;
      final open = await _asr.openLocalTranscription();
      if (cancelRequested()) return cancelledOutcome();
      // (iv) Re-check after the handle opened, before any request.
      final postOpenLoss = pausedIfLost();
      if (postOpenLoss != null) return postOpenLoss;
      if (!open.isReady) {
        return LocalTranscriptionOutcome.failed(
          open.unavailableReason ?? AppL10n.current.asrHealthNotConfigured,
        );
      }
      final client = open.client!;
      // (vi) Defensive: the handle captured a destination that differs from
      // the authorized one (for example one that appeared while opening).
      final clientDestination = client.destination;
      if (authorization != null &&
          clientDestination != authorization.destination) {
        final loss =
            observedLoss ??
            _transcriptionLoss(authorization) ??
            _TranscriptionLoss(off: false, next: clientDestination);
        return _pausedLocalTranscriptionOutcome(
          auth: authorization,
          loss: loss,
          remainingPaths: <String>[path],
        );
      }
      localSecrets = client.secretValues.isEmpty && client.bearer != null
          ? <String>[client.bearer!]
          : client.secretValues;
      final noticeKeys = <String>[];
      void recordNotice(String key) {
        if (key.isNotEmpty && !noticeKeys.contains(key)) noticeKeys.add(key);
      }

      bool transcribeCancelled() {
        if (cancelRequested()) return true;
        return lossNow() != null;
      }

      List<TranscriptSegment>? localSegments;
      final String text;
      if (client.supportsBoundedPcm) {
        text = await const LocalTranscriptionService().transcribeBounded(
          path: path,
          run: (file, callbacks) => client.transcribeBounded(
            file,
            AsrLocalPcmCallbacks(
              onProgress: callbacks.onProgress,
              isCancelled: callbacks.isCancelled,
              verifyUnchanged: callbacks.verifyUnchanged,
              onNotice: (key) {
                recordNotice(key);
                callbacks.onNotice(key);
              },
              onSegments: (segments) {
                localSegments = List<TranscriptSegment>.unmodifiable(segments);
              },
            ),
          ),
          onProgress: (uploaded, fraction) {
            if (_disposed) return;
            final job = _localTranscription.value;
            if (job == null || job.path != path) return;
            _localTranscription.value = job.copyWith(
              uploadedChunks: uploaded,
              fraction: fraction,
              starting: false,
            );
          },
          isCancelled: transcribeCancelled,
          onNotice: recordNotice,
        );
      } else if (client.supportsWholeFilePcm) {
        text = await const LocalTranscriptionService().transcribeWholeFile(
              path: path,
              run: (pcm16k, {
                required onProgress,
                required isCancelled,
                required verifyUnchanged,
                required onNotice,
              }) => client.transcribePcm16k(
                pcm16k,
                AsrLocalPcmCallbacks(
                  onProgress: onProgress,
                  isCancelled: isCancelled,
                  verifyUnchanged: verifyUnchanged,
                  onNotice: (key) {
                    recordNotice(key);
                    onNotice(key);
                  },
                  onSegments: (segments) {
                    localSegments = List<TranscriptSegment>.unmodifiable(
                      segments,
                    );
                  },
                ),
              ),
              onProgress: (uploaded, fraction) {
                if (_disposed) return;
                final job = _localTranscription.value;
                if (job == null || job.path != path) return;
                _localTranscription.value = job.copyWith(
                  uploadedChunks: uploaded,
                  fraction: fraction,
                  starting: false,
                );
              },
              isCancelled: transcribeCancelled,
              onNotice: recordNotice,
            );
      } else {
        text = await const LocalTranscriptionService().transcribe(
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
              isCancelled: transcribeCancelled,
            );
      }
      // (x) Never commit (or even evaluate) a result after a loss or a cancel.
      if (cancelRequested()) return cancelledOutcome();
      final postTranscribeLoss = pausedIfLost();
      if (postTranscribeLoss != null) return postTranscribeLoss;
      final noticeKey = _selectLocalNoticeKey(noticeKeys);
      final notice = noticeKey == null
          ? null
          : _localTranscriptionNoticeText(noticeKey);
      final partial = noticeKeys.any(_isLocalPartialNoticeKey);
      final trimmed = text.trim();
      if (trimmed.isEmpty) {
        // A partial result may never erase an existing complete transcript and
        // may never write empty text over it; otherwise empty text fails
        // before commit.
        if (partial &&
            _hasCompleteExistingTranscript(fileId: fileId, path: path)) {
          final preApplyLoss = pausedIfLost();
          if (preApplyLoss != null) return preApplyLoss;
          return await _applyLocalTranscript(
            fileId: fileId,
            path: path,
            text: '',
            segments: localSegments,
            notice: notice,
            noticeKey: noticeKey,
            deleteSeqFloor: deleteSeqFloor,
            partial: true,
          );
        }
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorTranscriptionEmpty,
        );
      }
      final preApplyLoss = pausedIfLost();
      if (preApplyLoss != null) return preApplyLoss;
      return await _applyLocalTranscript(
        fileId: fileId,
        path: path,
        text: trimmed,
        segments: localSegments,
        notice: notice,
        noticeKey: noticeKey,
        deleteSeqFloor: deleteSeqFloor,
        partial: partial,
      );
    } on LocalTranscriptionCancelled {
      if (_disposed) return cancelledOutcome();
      final loss = observedLoss ?? lossNow();
      if (loss != null) {
        return _pausedLocalTranscriptionOutcome(
          auth: authorization,
          loss: loss,
          remainingPaths: <String>[path],
        );
      }
      return cancelledOutcome();
    } on AsrLocalProfileException catch (error) {
      final lost = pausedIfLost();
      if (lost != null) return lost;
      final base = redactAsrSecretText(
        error.message,
        secrets: localSecrets,
      );
      final notice = error.noticeKey == null
          ? null
          : _localTranscriptionNoticeText(error.noticeKey!);
      return LocalTranscriptionOutcome.failed(
        notice == null ? base : '$base\n$notice',
      );
    } on LocalTranscriptionFailure catch (error) {
      final lost = pausedIfLost();
      if (lost != null) return lost;
      return LocalTranscriptionOutcome.failed(
        redactAsrSecretText(error.message, secrets: localSecrets),
      );
    } on AsrTransportException catch (error) {
      final lost = pausedIfLost();
      if (lost != null) return lost;
      return LocalTranscriptionOutcome.failed(
        redactAsrSecretText(error.message, secrets: localSecrets),
      );
    } on FileSystemException catch (error) {
      // A raw I/O error from reading the recording names the absolute path.
      // The bounded and whole-file clients already report a localized cause;
      // this covers the remaining legacy reader, on screen and in the log.
      final lost = pausedIfLost();
      if (lost != null) return lost;
      final osError = error.osError?.errorCode;
      stderr.writeln(
        '[Asr] local transcription failed: ${error.runtimeType}'
        '${osError == null ? '' : ' (OS Error: $osError)'}',
      );
      final l = AppL10n.current;
      return LocalTranscriptionOutcome.failed(
        error is PathNotFoundException
            ? l.errorRecordingFileMissing
            : l.asrLocalFileUnreadable,
      );
    } catch (error) {
      final lost = pausedIfLost();
      if (lost != null) return lost;
      final safe = redactAsrSecretText('$error', secrets: localSecrets);
      stderr.writeln('[Asr] local transcription failed: $safe');
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorTranscriptionFailed(safe),
      );
    } finally {
      if (!_disposed) {
        _localTranscription.value = null;
        notifyListeners(); // 结束边沿：成功/取消/失败/异常共用
      }
    }
  }

  /// Notice keys that mark the transcription result as known-incomplete, in
  /// selector priority order.
  static const List<String> _localPartialNoticeKeys = <String>[
    'settingsAsrLocalTruncatedNotice',
    'settingsAsrLocalPartialNotice',
  ];

  bool _isLocalPartialNoticeKey(String key) =>
      _localPartialNoticeKeys.contains(key);

  String? _localTranscriptionNoticeText(String key) {
    final l = AppL10n.current;
    return switch (key) {
      'settingsAsrFallbackIatNotice' => l.settingsAsrFallbackIatNotice,
      'settingsAsrLocalPartialNotice' => l.settingsAsrLocalPartialNotice,
      'settingsAsrLocalTruncatedNotice' => l.settingsAsrLocalTruncatedNotice,
      _ => null,
    };
  }

  /// Selects the notice key shown for one offline transcription run.
  ///
  /// Priority: the truncated key, then the failed-segment partial key, then
  /// the first key with rendered notice text, then the first raw key. Returns
  /// null when no notice was recorded.
  String? _selectLocalNoticeKey(Iterable<String> keys) {
    final list = keys.toList(growable: false);
    if (list.isEmpty) return null;
    for (final preferred in _localPartialNoticeKeys) {
      if (list.contains(preferred)) return preferred;
    }
    for (final key in list) {
      if (_localTranscriptionNoticeText(key) != null) return key;
    }
    return list.first;
  }

  /// 请求取消当前本地转写；只翻窄信号（UI 由 ValueListenableBuilder 刷新），
  /// 实际停止发生在下一个分块边界。
  void cancelLocalTranscription() {
    if (_disposed) return;
    final job = _localTranscription.value;
    if (job == null || job.cancelling) return;
    _localTranscription.value = job.copyWith(cancelling: true);
  }

  /// Request stopping a running [transcribeLocalExports] batch and forward the
  /// cancel to the active item so it stops cleanly at the next chunk boundary
  /// while already-completed items remain persisted.
  void cancelBatchTranscription() {
    if (_disposed || !_batchTranscriptionRunning) return;
    final changed = !_batchTranscriptionCancelRequested;
    _batchTranscriptionCancelRequested = true;
    cancelLocalTranscription();
    if (changed) notifyListeners();
  }

  /// Serial batch offline transcription over [paths].
  ///
  /// Input paths are deduplicated preserving order. When [overwriteExisting]
  /// is false, items that already have a non-empty transcript are counted in
  /// [BatchTranscriptionOutcome.skipped] and never added to
  /// [BatchTranscriptionOutcome.remainingPaths].
  Future<BatchTranscriptionOutcome> transcribeLocalExports(
    Iterable<String> paths, {
    bool overwriteExisting = false,
  }) async {
    final requested = <String>[];
    final seen = <String>{};
    for (final path in paths) {
      if (seen.add(path)) requested.add(path);
    }
    if (requested.isEmpty) {
      return const BatchTranscriptionOutcome(
        transcribed: 0,
        skipped: 0,
        failed: <BatchTranscriptionFailure>[],
        remainingPaths: <String>[],
        cancelled: false,
      );
    }
    if (_disposed) {
      final reason = AppL10n.current.errorAppExiting;
      return BatchTranscriptionOutcome(
        transcribed: 0,
        skipped: 0,
        failed: <BatchTranscriptionFailure>[
          for (final path in requested) (path: path, reason: reason),
        ],
        remainingPaths: List<String>.of(requested),
        cancelled: false,
      );
    }
    if (_batchTranscriptionRunning || localTranscription.value != null) {
      final reason = AppL10n.current.errorTranscriptionBusy;
      return BatchTranscriptionOutcome(
        transcribed: 0,
        skipped: 0,
        failed: <BatchTranscriptionFailure>[
          for (final path in requested) (path: path, reason: reason),
        ],
        remainingPaths: List<String>.of(requested),
        cancelled: false,
      );
    }
    final hardBlocked =
        _nonAutoTransferMutationBlockedReason ??
        (_wavCleanupRunning ? M.wavCleanupRunning : null);
    if (hardBlocked != null) {
      final reason = hardBlocked.text(AppL10n.current);
      return BatchTranscriptionOutcome(
        transcribed: 0,
        skipped: 0,
        failed: <BatchTranscriptionFailure>[
          for (final path in requested) (path: path, reason: reason),
        ],
        remainingPaths: List<String>.of(requested),
        cancelled: false,
      );
    }

    _batchTranscriptionRunning = true;
    _batchTranscriptionCancelRequested = false;
    _batchProgress = null;
    // A new task supersedes any paused batch waiting for a decision.
    _pendingTranscriptionApproval = null;
    notifyListeners();

    var transcribed = 0;
    var unpersisted = 0;
    var keptExisting = 0;
    var partialNoticeCount = 0;
    String? firstNotice;
    var skipped = 0;
    var cancelled = false;
    final failed = <BatchTranscriptionFailure>[];
    final remainingPaths = <String>[];
    _TranscriptionAuthorization? authorization;
    _TranscriptionLoss? pausedLoss;

    try {
      await _ensureTranscriptionProfilesLoaded();
      authorization = _transcriptionAuthorization();
      if (autoTransferActive) {
        await _yieldAutoTransfer();
      }
      await _transcriptsLoaded;
      if (_disposed) {
        remainingPaths.addAll(requested);
      } else if (_batchTranscriptionCancelRequested) {
        cancelled = true;
        remainingPaths.addAll(requested);
      } else if (_localMutationBlockedReason != null) {
        final reason = _localMutationBlockedReason!.text(AppL10n.current);
        for (final path in requested) {
          failed.add((path: path, reason: reason));
          remainingPaths.add(path);
        }
      } else {
        var plannedTotal = 0;
        for (final path in requested) {
          if (!exportedPaths.contains(path)) continue;
          if (ExportCatalog.isEncryptedRawPath(path)) continue;
          final view = recordingView(
            RecordingReference(fileId: fileIdFromPath(path), path: path),
          );
          if (view.audioLocked) continue;
          if (!overwriteExisting &&
              (transcriptForPath(path) ?? '').trim().isNotEmpty) {
            continue;
          }
          plannedTotal++;
        }

        var activeIndex = 0;
        for (var i = 0; i < requested.length; i++) {
          final path = requested[i];
          if (_disposed) {
            remainingPaths.addAll(requested.skip(i));
            break;
          }
          if (_batchTranscriptionCancelRequested) {
            cancelled = true;
            remainingPaths.addAll(requested.skip(i));
            break;
          }
          // No new item may start once the authorized destination changed.
          final topLoss = _transcriptionLoss(authorization);
          if (topLoss != null) {
            pausedLoss = topLoss;
            remainingPaths.addAll(requested.skip(i));
            break;
          }
          if (!exportedPaths.contains(path)) {
            failed.add((
              path: path,
              reason: AppL10n.current.errorRecordingNotFoundRefresh,
            ));
            remainingPaths.add(path);
            continue;
          }
          final view = recordingView(
            RecordingReference(fileId: fileIdFromPath(path), path: path),
          );
          if (view.audioLocked) {
            failed.add((
              path: path,
              reason: AppL10n.current.errorRecordingInUse,
            ));
            remainingPaths.add(path);
            continue;
          }
          if (ExportCatalog.isEncryptedRawPath(path)) {
            failed.add((
              path: path,
              reason: AppL10n.current.libraryEncryptedCannotTranscribe,
            ));
            remainingPaths.add(path);
            continue;
          }
          if (!overwriteExisting &&
              (transcriptForPath(path) ?? '').trim().isNotEmpty) {
            skipped++;
            continue;
          }

          activeIndex++;
          final total = activeIndex > plannedTotal ? activeIndex : plannedTotal;
          _batchProgress = BatchProgress(
            kind: BatchProgressKind.localTranscribe,
            index: activeIndex,
            total: total,
            label: view.title,
            canCancel: true,
          );
          notifyListeners();

          await Future<void>.delayed(Duration.zero);
          if (_disposed) {
            remainingPaths.addAll(requested.skip(i));
            break;
          }
          if (_batchTranscriptionCancelRequested) {
            cancelled = true;
            remainingPaths.addAll(requested.skip(i));
            break;
          }

          if (autoTransferActive) {
            await _yieldAutoTransfer();
          }
          final outcome = await _transcribeLocalExportCore(
            path,
            authorization: authorization,
            fromBatch: true,
          );
          if (_disposed) {
            if (outcome.status != LocalTranscriptionStatus.done &&
                outcome.status != LocalTranscriptionStatus.doneUnpersisted &&
                outcome.status != LocalTranscriptionStatus.keptExisting) {
              remainingPaths.add(path);
            }
            remainingPaths.addAll(requested.skip(i + 1));
            break;
          }
          switch (outcome.status) {
            case LocalTranscriptionStatus.done:
              transcribed++;
              if (outcome.notice != null && outcome.notice!.isNotEmpty) {
                partialNoticeCount++;
                firstNotice ??= outcome.notice;
              }
            case LocalTranscriptionStatus.doneUnpersisted:
              unpersisted++;
              if (outcome.notice != null && outcome.notice!.isNotEmpty) {
                partialNoticeCount++;
                firstNotice ??= outcome.notice;
              }
            case LocalTranscriptionStatus.keptExisting:
              keptExisting++;
              if (outcome.notice != null && outcome.notice!.isNotEmpty) {
                partialNoticeCount++;
                firstNotice ??= outcome.notice;
              }
            case LocalTranscriptionStatus.cancelled:
              cancelled = true;
              remainingPaths.add(path);
              remainingPaths.addAll(requested.skip(i + 1));
              i = requested.length;
            case LocalTranscriptionStatus.destinationChanged:
              pausedLoss = _TranscriptionLoss(
                off: outcome.destinationOff,
                next: outcome.newDestination,
              );
              remainingPaths.addAll(requested.skip(i));
              i = requested.length;
            case LocalTranscriptionStatus.failed:
              failed.add((path: path, reason: outcome.message));
              remainingPaths.add(path);
          }
        }
        if (pausedLoss != null) {
          _pendingTranscriptionApproval = PendingTranscriptionApproval(
            remainingPaths: List<String>.unmodifiable(remainingPaths),
            overwriteExisting: overwriteExisting,
            previousDestination: authorization?.destination,
            newDestination: pausedLoss.next,
            destinationOff: pausedLoss.off,
          );
        } else if (_batchTranscriptionCancelRequested) {
          cancelled = true;
        }
      }
    } finally {
      _batchTranscriptionRunning = false;
      _batchTranscriptionCancelRequested = false;
      if (_batchProgress?.kind == BatchProgressKind.localTranscribe) {
        _batchProgress = null;
      }
      if (!_disposed) {
        notifyListeners();
        _scheduleAutoTransferMissing();
      }
    }

    return BatchTranscriptionOutcome(
      transcribed: transcribed,
      skipped: skipped,
      failed: failed,
      remainingPaths: remainingPaths,
      cancelled: cancelled,
      unpersisted: unpersisted,
      partialNoticeCount: partialNoticeCount,
      firstNotice: firstNotice,
      keptExisting: keptExisting,
      destinationChanged: pausedLoss != null,
      destinationOff: pausedLoss?.off ?? false,
      previousDestination: pausedLoss == null
          ? null
          : authorization?.destination,
      newDestination: pausedLoss?.next,
    );
  }

  /// The paused batch waiting for a destination decision, if any.
  PendingTranscriptionApproval? get pendingTranscriptionApproval =>
      _pendingTranscriptionApproval;

  /// Approves the pending destination change and continues the paused batch.
  ///
  /// Returns null when there is nothing pending. When the active destination
  /// is neither the one the pause reported nor the one the batch started
  /// with, the approval stays paused with the updated destination and sends
  /// nothing. Otherwise the remaining items run as a fresh batch whose new
  /// destination snapshot is the explicit consent.
  Future<BatchTranscriptionOutcome?>
  approvePendingTranscriptionDestination() async {
    final pending = _pendingTranscriptionApproval;
    if (pending == null || _disposed) return null;
    final current = _asr.localTranscriptionDestination;
    if (pending.destinationOff) {
      if (!asrEnabled) {
        // The modal dialog cannot turn ASR back on: keep waiting with no
        // request leaving until the user cancels and re-runs transcription.
        return _pausedBatchOutcomeFromPending(pending);
      }
      if (current != null &&
          (current == pending.previousDestination ||
              current == pending.newDestination)) {
        _pendingTranscriptionApproval = null;
        return transcribeLocalExports(
          pending.remainingPaths,
          overwriteExisting: pending.overwriteExisting,
        );
      }
      final updated = PendingTranscriptionApproval(
        remainingPaths: pending.remainingPaths,
        overwriteExisting: pending.overwriteExisting,
        previousDestination: pending.previousDestination,
        newDestination: current,
        destinationOff: false,
      );
      _pendingTranscriptionApproval = updated;
      return _pausedBatchOutcomeFromPending(updated);
    }
    if (current == pending.newDestination ||
        current == pending.previousDestination) {
      _pendingTranscriptionApproval = null;
      return transcribeLocalExports(
        pending.remainingPaths,
        overwriteExisting: pending.overwriteExisting,
      );
    }
    final updated = PendingTranscriptionApproval(
      remainingPaths: pending.remainingPaths,
      overwriteExisting: pending.overwriteExisting,
      previousDestination: pending.previousDestination,
      newDestination: current,
      destinationOff: false,
    );
    _pendingTranscriptionApproval = updated;
    return _pausedBatchOutcomeFromPending(updated);
  }

  /// Cancels the remaining items of a paused batch and returns their paths.
  List<String> cancelPendingTranscriptionDestination() {
    final pending = _pendingTranscriptionApproval;
    if (pending == null) return const <String>[];
    _pendingTranscriptionApproval = null;
    return List<String>.unmodifiable(pending.remainingPaths);
  }

  /// Download one device recording (when not already complete locally) and
  /// immediately transcribe it offline.
  ///
  /// Profile mode loads the profile document on demand before the configured
  /// check, like the batch and single-file entries. Another task may claim
  /// during that await, so the synchronous guards run again afterwards and
  /// neither the claim nor the pending clear happens before the configured
  /// check.
  Future<LocalTranscriptionOutcome> downloadAndTranscribeDeviceFile(
    OfflineFileEntry file,
  ) async {
    LocalTranscriptionOutcome? preGuardRejection() {
      if (_disposed) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorAppExiting,
        );
      }
      if (_downloadAndTranscribeRunning ||
          _batchTranscriptionRunning ||
          localTranscription.value != null) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorTranscriptionBusy,
        );
      }
      final hardBlocked =
          _nonAutoTransferMutationBlockedReason ??
          (_wavCleanupRunning ? M.wavCleanupRunning : null);
      if (hardBlocked != null) {
        return LocalTranscriptionOutcome.failed(
          hardBlocked.text(AppL10n.current),
        );
      }
      if (_liveProcessing ||
          _isRecordingAudioLocked(file.fileId, localPathFor(file.fileId))) {
        return LocalTranscriptionOutcome.failed(
          M.blockedWaitForSave.text(AppL10n.current),
        );
      }
      return null;
    }

    final initialRejection = preGuardRejection();
    if (initialRejection != null) return initialRejection;
    if (_asr.profilesEnabled && !_asr.profilesLoaded) {
      await _ensureTranscriptionProfilesLoaded();
      final racedRejection = preGuardRejection();
      if (racedRejection != null) return racedRejection;
    }
    if (!asrConfigured) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.asrHealthNotConfigured,
      );
    }
    if (_transcriptsLoadFailed) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorTranscriptStoreUnreadable,
      );
    }

    _downloadAndTranscribeRunning = true;
    // A new task supersedes any paused batch waiting for a decision.
    _pendingTranscriptionApproval = null;
    final authorization = _transcriptionAuthorization();
    try {
      if (autoTransferActive) {
        await _yieldAutoTransfer();
      }
      if (_disposed) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorAppExiting,
        );
      }
      final postYieldBlocked = _localMutationBlockedReason;
      if (postYieldBlocked != null) {
        return LocalTranscriptionOutcome.failed(
          postYieldBlocked.text(AppL10n.current),
        );
      }
      if (_liveProcessing ||
          _isRecordingAudioLocked(file.fileId, localPathFor(file.fileId))) {
        return LocalTranscriptionOutcome.failed(
          M.blockedWaitForSave.text(AppL10n.current),
        );
      }
      final existingPath = localPathFor(file.fileId);
      if (existingPath != null &&
          !ExportCatalog.isEncryptedRawPath(existingPath) &&
          await hasCompleteLocalExportCopy(file.fileId)) {
        if (_disposed) {
          return LocalTranscriptionOutcome.failed(
            AppL10n.current.errorAppExiting,
          );
        }
        final resolvedPath = localPathFor(file.fileId) ?? existingPath;
        if (!ExportCatalog.isEncryptedRawPath(resolvedPath)) {
          return await _transcribeLocalExportCore(
            resolvedPath,
            authorization: authorization,
          );
        }
      }

      if (_disposed) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorAppExiting,
        );
      }
      if (deviceTakeMayBeOpen) {
        return LocalTranscriptionOutcome.failed(
          M.blockedTakeUnknown.text(AppL10n.current),
        );
      }
      if (!connected || !_ble.isConnected) {
        return LocalTranscriptionOutcome.failed(
          M.connectBleFirst.text(AppL10n.current),
        );
      }
      if (!canDownloadOverBle) {
        return LocalTranscriptionOutcome.failed(
          M.blockedTransferBusy.text(AppL10n.current),
        );
      }

      _lastManualPullResult = null;
      await downloadFileOverBle(file);
      if (_disposed) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorAppExiting,
        );
      }
      final pullResult = _lastManualPullResult;
      if (pullResult == _BleDownloadResult.cancelled ||
          _userCancelledExportIds.contains(file.fileId)) {
        return LocalTranscriptionOutcome(
          status: LocalTranscriptionStatus.cancelled,
          message: AppL10n.current.errorDownloadCancelled,
        );
      }
      if (pullResult == _BleDownloadResult.disconnected) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorConnectionInterrupted,
        );
      }
      if (pullResult == _BleDownloadResult.recordingInUse) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.errorRecordingInUse,
        );
      }
      if (pullResult == _BleDownloadResult.failed) {
        return LocalTranscriptionOutcome.failed(
          errorMessage ?? AppL10n.current.errorDownloadFailed,
        );
      }
      if (pullResult != _BleDownloadResult.downloaded &&
          pullResult != _BleDownloadResult.skipped) {
        return LocalTranscriptionOutcome.failed(
          errorMessage ?? AppL10n.current.errorDownloadFailed,
        );
      }

      final localPath = localPathFor(file.fileId);
      if (localPath == null) {
        return LocalTranscriptionOutcome.failed(
          errorMessage ?? AppL10n.current.errorDownloadFailed,
        );
      }
      if (ExportCatalog.isEncryptedRawPath(localPath)) {
        return LocalTranscriptionOutcome.failed(
          AppL10n.current.libraryEncryptedCannotTranscribe,
        );
      }
      return await _transcribeLocalExportCore(
        localPath,
        authorization: authorization,
      );
    } finally {
      _downloadAndTranscribeRunning = false;
      if (!_disposed) _scheduleAutoTransferMissing();
    }
  }

  /// Test seam for subclasses that override [downloadFileOverBle] without
  /// driving [BleFilePull].
  @visibleForTesting
  void markManualPullSucceededForTesting({bool skipped = false}) {
    _lastManualPullResult = skipped
        ? _BleDownloadResult.skipped
        : _BleDownloadResult.downloaded;
  }

  Future<void> _asrOpTail = Future<void>.value();

  /// 设置页开关（默认关）。开启前必须探测通过（fail-closed：未配置/不可达时
  /// 开关保持关闭并给出原因）；关闭时先落库已转写文本再停止客户端。
  Future<void> setAsrEnabled(bool value) {
    return _enqueueAsrOp(() async {
      final previous = asrEnabled;
      if (previous == value) return;
      try {
        if (value) {
          if (_asr.profilesEnabled && !_asr.profilesLoaded) {
            await _asr.loadProfiles(publishHealth: false);
            _adoptAsrProfilesDocument(_asr.profilesDocument);
          }
          final active = _asr.activeProfile;
          if (active != null && AsrLocalEngineProfile.matches(active)) {
            // Local MLX engine: verify model readiness on disk without
            // spawning the helper with `--idle-timeout 120`, then arm on demand
            // and attach any live take so the helper spawns once with
            // `--idle-timeout 0` while audio buffers from t=0.
            final availability = await _asr.checkLocalEngineModelReady(
              publishUnavailable: true,
            );
            if (!availability.available) {
              notifyListeners();
              return;
            }
            await _asr.setEnabled(true);
            if (_asr.lastEnabledSaveFailed) {
              notifyListeners();
              return;
            }
            if (_asr.profilesLoaded) {
              _adoptAsrProfilesDocument(_asr.profilesDocument);
            }
            asrEnabled = true;
            _asr.startLocalEngineOnDemand();
            _asrNotifiedTakeTokens.clear();
            _attachLiveTakeToAsrIfRecording();
          } else {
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
            if (_asr.profilesLoaded) {
              _adoptAsrProfilesDocument(_asr.profilesDocument);
            }
            asrEnabled = true;
            _asr.start();
            _asrNotifiedTakeTokens.clear();
            _attachLiveTakeToAsrIfRecording();
          }
        } else {
          final snapshot = _captureAsrStopSnapshot();
          await _asr.setEnabled(false);
          if (_asr.lastEnabledSaveFailed) {
            notifyListeners();
            return;
          }
          if (_asr.profilesLoaded) {
            _adoptAsrProfilesDocument(_asr.profilesDocument);
          }
          _commitLivePartialBeforeAsrStop(snapshot: snapshot);
          asrEnabled = false;
          _asrNotifiedTakeTokens.clear();
          _pendingAsrFinals.clear();
          _asrResumePrefixByToken.clear();
          _clearLivePartial(immediate: true);
          try {
            await _asr.stop();
          } catch (error) {
            stderr.writeln(
              '[Asr] stop after disable failed: ${redactAsrSecretText('$error')}',
            );
          }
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

  /// 供设置页加载/重载服务配置（只读本地配置，不联网）。
  Future<AsrSettings> loadAsrSettings() => _asr.loadSettings();

  /// 保存服务配置；Key 只写入 Keychain/内存，绝不进入 settings JSON。
  /// 服务运行中时会用新配置重连。
  Map<String, Object?>? _pendingLegacyAsrProfileOptions;

  /// Carries legacy quick-preset options into the next [saveAsrSettings]
  /// call without changing its public signature.
  void setPendingLegacyAsrProfileOptions(Map<String, Object?>? options) {
    _pendingLegacyAsrProfileOptions = options;
  }

  Future<AsrSettingsApplyResult> saveAsrSettings(
    AsrSettings settings, {
    String? apiKey,
    bool clearKey = false,
  }) {
    return _enqueueAsrOp(() async {
      final snapshot = _captureAsrStopSnapshot();
      final profileOptions = _pendingLegacyAsrProfileOptions;
      _pendingLegacyAsrProfileOptions = null;
      _asr.setPendingLegacyProfileOptions(profileOptions);
      final result = await _asr.applySettings(
        settings.copyWith(enabled: asrEnabled),
        apiKey: apiKey,
        clearKey: clearKey,
      );
      if (result.ok &&
          asrEnabled &&
          (!result.settings.enabled || !result.settings.hasBaseUrl)) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        asrEnabled = false;
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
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
    AsrApiProtocol protocol = AsrApiProtocol.openAi,
  }) => _asr.testTranscription(
    baseUrl: baseUrl,
    model: model,
    language: language,
    timeoutMs: timeoutMs,
    apiKey: apiKey,
    protocol: protocol,
  );

  // ── Profile hub (schema 2) ───────────────────────────────────────────

  /// Latest loaded profile document (local-only).
  AsrProfilesDocument asrProfilesDocument = AsrProfilesDocument.empty;
  bool asrProfilesLoaded = false;
  bool asrProfilesUnsupportedSchema = false;
  bool asrProfilesCorrupt = false;
  bool asrProfilesBlocked = false;
  final Map<String, AsrProfileCredentialStatus> _asrProfileCredentials =
      <String, AsrProfileCredentialStatus>{};

  List<AsrProfile> get asrProfiles => asrProfilesDocument.profiles;
  String? get activeAsrProfileId => asrProfilesDocument.activeProfileId;

  AsrProfileCredentialStatus asrProfileCredentialStatusFor(String profileId) =>
      _asrProfileCredentials[profileId] ?? AsrProfileCredentialStatus.missing;

  void _adoptAsrProfilesDocument(AsrProfilesDocument document) {
    asrProfilesDocument = document;
    asrProfilesLoaded = true;
    asrProfilesUnsupportedSchema = document.unsupportedSchema;
    asrProfilesCorrupt = document.corrupt;
    asrProfilesBlocked = _asr.profilesBlocked;
    final ids = <String>{for (final profile in document.profiles) profile.id};
    _asrProfileCredentials.removeWhere((id, _) => !ids.contains(id));
  }

  Future<void> _refreshAsrProfileCredentials() async {
    for (final profile in asrProfilesDocument.profiles) {
      try {
        _asrProfileCredentials[profile.id] =
            await _asr.profileCredentialStatus(profile);
      } catch (_) {
        _asrProfileCredentials[profile.id] =
            AsrProfileCredentialStatus.unconfirmed;
      }
    }
  }

  /// Loads profiles, migrates the legacy config once and refreshes credential
  /// completeness badges. Local-only, no network.
  Future<AsrProfilesDocument> loadAsrProfiles() {
    return _enqueueAsrOp(() async {
      AsrProfilesDocument document;
      try {
        document = await _asr.loadProfiles();
      } catch (_) {
        document = AsrProfilesDocument(corrupt: true);
      }
      _adoptAsrProfilesDocument(document);
      await _refreshAsrProfileCredentials();
      notifyListeners();
      return document;
    });
  }

  /// Switches the active profile (null = Off). Selecting while `autoTranscribe`
  /// is off only writes the selection with zero probe; when ASR is already
  /// enabled (or when returning from Off with `autoTranscribe == true`), live
  /// ASR is armed/probed/started for the new profile and any active recording
  /// attaches immediately without losing earlier text.
  Future<bool> setActiveAsrProfile(String? profileId) {
    return _enqueueAsrOp(() async {
      final wasEnabled = asrEnabled;
      final previousProfileId = activeAsrProfileId ?? _asr.activeProfile?.id;
      final switchingProfile = profileId != previousProfileId;
      final snapshot = switchingProfile ? _captureAsrStopSnapshot() : null;
      bool ok;
      try {
        ok = await _asr.setActiveProfile(profileId);
      } catch (_) {
        ok = false;
      }
      if (!ok) {
        notifyListeners();
        return false;
      }
      _adoptAsrProfilesDocument(_asr.profilesDocument);
      await _refreshAsrProfileCredentials();
      if (switchingProfile) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
      }
      if (profileId == null) {
        if (asrEnabled) {
          asrEnabled = false;
        }
        try {
          await _asr.stop();
        } catch (_) {}
      } else {
        final shouldEnable = wasEnabled || asrProfilesDocument.autoTranscribe;
        if (shouldEnable) {
          await _armOrStartActiveProfile();
        }
      }
      notifyListeners();
      return true;
    });
  }

  Future<AsrProfileSaveResult> saveAsrProfile({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) {
    return _enqueueAsrOp(() async {
      final previousActive = _asr.activeProfile;
      final previousActiveId = activeAsrProfileId ?? previousActive?.id;
      final isLocalNonLaunchEdit =
          previousActive != null &&
          previousActive.id == profile.id &&
          AsrLocalEngineProfile.matches(previousActive) &&
          AsrLocalEngineProfile.matches(profile) &&
          AsrLocalEngineProfile.sameLaunchParams(previousActive, profile);
      final snapshot = _captureAsrStopSnapshot();
      AsrProfileSaveResult result;
      try {
        result = await _asr.saveProfile(
          profile: profile,
          secretFields: secretFields,
          clearSecret: clearSecret,
        );
      } catch (error) {
        result = AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: redactAsrSecretText('$error'),
          document: asrProfilesDocument,
          profile: profile,
        );
      }
      _adoptAsrProfilesDocument(result.document);
      await _refreshAsrProfileCredentials();
      if (result.ok && asrEnabled && activeAsrProfileId == null) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        asrEnabled = false;
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
        try {
          await _asr.stop();
        } catch (_) {}
      } else if (result.ok &&
          asrEnabled &&
          profile.id == previousActiveId &&
          !isLocalNonLaunchEdit) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
        _attachLiveTakeToAsrIfRecording();
      }
      notifyListeners();
      return result;
    });
  }

  /// Saves a profile and makes it active atomically inside one ASR queue
  /// operation. Unlike [saveAsrProfile] alone (which preserves the legacy
  /// single-config rule of turning the master switch off when no profile is
  /// active), this entry keeps [asrEnabled] on (or restores it when
  /// `autoTranscribe` is true) and arms/starts the newly active profile so the
  /// first local-engine selection cannot silently disable live transcription.
  Future<AsrProfileSaveResult> saveAsrProfileAndActivate({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) {
    return _enqueueAsrOp(() async {
      final wasEnabled = asrEnabled;
      final previousActive = _asr.activeProfile;
      final previousProfileId = activeAsrProfileId ?? previousActive?.id;
      final switchingProfile = profile.id != previousProfileId;
      final isLocalNonLaunchEdit =
          !switchingProfile &&
          previousActive != null &&
          activeAsrProfileId == profile.id &&
          AsrLocalEngineProfile.matches(previousActive) &&
          AsrLocalEngineProfile.matches(profile) &&
          AsrLocalEngineProfile.sameLaunchParams(previousActive, profile);
      final snapshot = _captureAsrStopSnapshot();
      AsrProfileSaveResult result;
      try {
        result = await _asr.saveProfile(
          profile: profile,
          secretFields: secretFields,
          clearSecret: clearSecret,
        );
      } catch (error) {
        result = AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: redactAsrSecretText('$error'),
          document: asrProfilesDocument,
          profile: profile,
        );
      }
      _adoptAsrProfilesDocument(result.document);
      await _refreshAsrProfileCredentials();
      if (!result.ok) {
        notifyListeners();
        return result;
      }
      if (isLocalNonLaunchEdit && wasEnabled) {
        if (!asrProfilesDocument.autoTranscribe) {
          await _asr.setEnabled(true);
          if (_asr.profilesLoaded) {
            _adoptAsrProfilesDocument(_asr.profilesDocument);
          }
        }
        notifyListeners();
        return AsrProfileSaveResult.ok(
          message: result.message,
          document: asrProfilesDocument,
          profile: asrProfilesDocument.profileById(profile.id) ?? result.profile,
        );
      }
      bool activated;
      try {
        activated = await _asr.setActiveProfile(profile.id);
      } catch (_) {
        activated = false;
      }
      if (!activated) {
        notifyListeners();
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: AppL10n.current.settingsAsrProfileNotFound,
          document: asrProfilesDocument,
          profile: result.profile,
        );
      }
      _adoptAsrProfilesDocument(_asr.profilesDocument);
      await _refreshAsrProfileCredentials();
      if (switchingProfile || wasEnabled) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
      }
      final shouldEnable = wasEnabled || asrProfilesDocument.autoTranscribe;
      if (shouldEnable) {
        if (wasEnabled && !asrProfilesDocument.autoTranscribe) {
          await _asr.setEnabled(true);
          if (_asr.profilesLoaded) {
            _adoptAsrProfilesDocument(_asr.profilesDocument);
          }
        }
        await _armOrStartActiveProfile();
      }
      notifyListeners();
      return AsrProfileSaveResult.ok(
        message: result.message,
        document: asrProfilesDocument,
        profile: asrProfilesDocument.profileById(profile.id) ?? result.profile,
      );
    });
  }

  Future<AsrProfileSaveResult> deleteAsrProfile(String profileId) {
    return _enqueueAsrOp(() async {
      final previousActiveId = activeAsrProfileId ?? _asr.activeProfile?.id;
      final snapshot = _captureAsrStopSnapshot();
      AsrProfileSaveResult result;
      try {
        result = await _asr.deleteProfile(profileId);
      } catch (error) {
        result = AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: redactAsrSecretText('$error'),
          document: asrProfilesDocument,
        );
      }
      _adoptAsrProfilesDocument(result.document);
      await _refreshAsrProfileCredentials();
      if ((activeAsrProfileId == null && asrEnabled) ||
          (result.ok && previousActiveId == profileId)) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        asrEnabled = false;
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
        try {
          await _asr.stop();
        } catch (_) {}
      }
      notifyListeners();
      return result;
    });
  }

  Future<AsrProfileSaveResult> retryPendingAsrProfileTransaction() {
    return _enqueueAsrOp(() async {
      final snapshot = _captureAsrStopSnapshot();
      AsrProfileSaveResult result;
      try {
        result = await _asr.retryPendingProfileTransaction();
      } catch (error) {
        result = AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: redactAsrSecretText('$error'),
          document: asrProfilesDocument,
        );
      }
      _adoptAsrProfilesDocument(result.document);
      await _refreshAsrProfileCredentials();
      if (activeAsrProfileId == null && asrEnabled) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        asrEnabled = false;
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
        try {
          await _asr.stop();
        } catch (_) {}
      }
      notifyListeners();
      return result;
    });
  }

  Future<AsrProfileSaveResult> discardPendingAsrProfileTransaction() {
    return _enqueueAsrOp(() async {
      final snapshot = _captureAsrStopSnapshot();
      AsrProfileSaveResult result;
      try {
        result = await _asr.discardPendingProfileTransaction();
      } catch (error) {
        result = AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: redactAsrSecretText('$error'),
          document: asrProfilesDocument,
        );
      }
      _adoptAsrProfilesDocument(result.document);
      await _refreshAsrProfileCredentials();
      if (activeAsrProfileId == null && asrEnabled) {
        _commitLivePartialBeforeAsrStop(snapshot: snapshot);
        asrEnabled = false;
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
        try {
          await _asr.stop();
        } catch (_) {}
      }
      notifyListeners();
      return result;
    });
  }

  String _activeAsrProviderId() {
    final profile = _asr.activeProfile;
    if (profile != null) return profile.provider;
    return _asr.settings.protocol == AsrApiProtocol.inference
        ? AsrProviderIds.inference
        : AsrProviderIds.openAi;
  }

  /// Tests a saved or draft profile with the 1.5 s synthetic tone. Does not
  /// change the live switch; a successful saved-profile test writes
  /// `verifiedAt` and clears failed health only when the tested draft matches
  /// the saved configuration, its tested credential equals the freshly read
  /// stored one, and [asrTestResponseGuard] (when installed) reports the
  /// response current.
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) async {
    final responseGuard = asrTestResponseGuard;
    bool isCurrent() => responseGuard?.call() ?? true;
    AsrTranscriptionTestResult result;
    String? testedFingerprint;
    try {
      final outcome = await _asr.testProfileForVerification(
        profile,
        secretFields: secretFields,
        persistVerification: false,
      );
      result = outcome.result;
      testedFingerprint = outcome.testedCredentialFingerprint;
    } catch (error) {
      result = AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.network,
        message: AppL10n.current.settingsAsrProfileTestFailed(
          redactAsrSecretText('$error', secrets: secretFields?.values ?? const <String>[]),
        ),
      );
    }
    final fingerprint = testedFingerprint;
    if (result.isSuccess && savedProfile) {
      await _enqueueAsrOp(() async {
        // No fingerprint, or stale: no verifiedAt, no health change, no notify.
        if (_disposed || fingerprint == null || !isCurrent()) return;
        final marked = await _asr.markProfileVerifiedFromTest(
          profile,
          testedCredentialFingerprint: fingerprint,
          stillCurrent: isCurrent,
        );
        if (marked == null) {
          // Draft differs or went stale: nothing else changes.
          return;
        }
        var changed = false;
        if (marked.ok) {
          _adoptAsrProfilesDocument(marked.document);
          await _refreshAsrProfileCredentials();
          changed = true;
        }
        if (_disposed) return;
        final prevHealth = _asr.health.value;
        _asr.clearFailedHealthForProfile(profile.id);
        if (_asr.health.value != prevHealth || changed) notifyListeners();
      });
    }
    return result;
  }

  String generateAsrProfileId() {
    for (var attempt = 0; attempt < 16; attempt++) {
      final candidate = AsrProfileStoreLimits.generateProfileId();
      if (asrProfilesDocument.profileById(candidate) == null) {
        return candidate;
      }
    }
    return 'p_${DateTime.now().microsecondsSinceEpoch.toRadixString(32).padLeft(8, '0').substring(0, 8)}';
  }

  @visibleForTesting
  void handleRecordAnnouncementForTesting(int fileId) =>
      _recordAnnouncedFileForAppTake(fileId);

  /// A known (`> 0`) transport duration that shrank cannot be the same take.
  ///
  /// `null`/`0` mean "unknown" (a missing list field parses as 0), and a
  /// pause→resume grows the value, which is the normal case.
  static bool _transportDurationMovedBackwards(int? persisted, int? current) {
    if (persisted == null || current == null) return false;
    if (persisted <= 0 || current <= 0) return false;
    return current < persisted;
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

  String? transcriptForPath(String path) {
    final raw = _rawTranscriptForPath(path);
    if (raw == null) return null;
    return applyTranscriptSpeakerAliases(
      normalizeSttText(raw),
      _speakerAliasesForPath(path),
    );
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
    if (!_transcriptWriteAllowed(path: path, source: 'speaker_rename')) {
      throw ArgumentError(AppL10n.current.errorSpeakerNotFound);
    }
    final id = speakerId.trim();
    final raw = _rawTranscriptForPath(path);
    if (id.isEmpty ||
        raw == null ||
        !extractTranscriptSpeakers(normalizeSttText(raw))
            .any((speaker) => speaker.id == id)) {
      throw ArgumentError(AppL10n.current.errorSpeakerNotFound);
    }

    var alias = value.trim();
    alias = alias.replaceFirst(RegExp(r'[:：]\s*$'), '').trimRight();
    if (alias.isEmpty) {
      throw ArgumentError(AppL10n.current.detailSpeakerNameRequired);
    }
    if (alias.runes.length > 40) {
      throw ArgumentError(AppL10n.current.errorSpeakerNameTooLong);
    }

    final defaultLabel = transcriptDefaultSpeakerLabel(id);
    final fileId = fileIdFromPath(path);
    if (isTranscriptDefaultSpeakerLabel(alias, id) &&
        _transcriptsLoadPending) {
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
    _noteSpeakerAliasWrite(path: path, fileId: fileId);
    notifyListeners();
    await _persistTranscripts();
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

  /// Resets the tap PCM decoder before a new recording's first frame arrives.
  ///
  /// A continuation of the same session (pause/resume) keeps the libopus state
  /// continuous; a fresh session must not inherit state from the last take.
  void _onTapSessionOpened(RealtimeSessionStart start) {
    if (start == RealtimeSessionStart.fresh) _pcmTapDecoder.reset();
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

  /// Whether the one-time disclosure for the existing 「用完自动清理设备录音」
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
  /// [silent] is for automatic refreshes (the app came back to the foreground):
  /// the read still takes the login-item latch, but nothing visible changes
  /// while it runs — the switch keeps its value and stays enabled, no busy row.
  /// Only valid once a status is known; with none it behaves like a visible
  /// read.
  Future<void> refreshLoginItemStatus({bool silent = false}) async {
    if (_disposed || _loginItemBusy) return;
    _loginItemBusy = true;
    _loginItemSilentRefresh = silent && _loginItemState != null;
    if (!_loginItemSilentRefresh) notifyListeners();
    final inFlight = _readLoginItemStatus();
    // Only a silent read may be waited out by a toggle; a visible refresh
    // keeps today's busy refusal.
    _loginItemRefreshInFlight = _loginItemSilentRefresh ? inFlight : null;
    try {
      await inFlight;
    } finally {
      if (identical(_loginItemRefreshInFlight, inFlight)) {
        _loginItemRefreshInFlight = null;
        _loginItemSilentRefresh = false;
      }
    }
  }

  /// Performs the status read started by [refreshLoginItemStatus] and
  /// publishes its result.
  Future<void> _readLoginItemStatus() async {
    LoginItemState state;
    try {
      state = await _loginItemService.readStatus();
    } catch (error) {
      state = LoginItemState(
        status: LoginItemStatus.error,
        detail: AppL10n.current.errorLoginItemReadFailed('$error'),
      );
    }
    _loginItemState = state;
    _loginItemBusy = false;
    if (!_disposed) notifyListeners();
  }

  /// Registers or unregisters the app as a login item.
  ///
  /// The request is only a trigger; the switch is always driven by a fresh
  /// system status read afterwards. A permission/approval state or an error is
  /// reported as a failure message, never as a successful toggle.
  Future<SettingsApplyResult> setLaunchAtLogin(bool enabled) async {
    // A silent refresh still holds the latch but must not refuse a toggle; any
    // visible refresh keeps the busy refusal below.
    await _loginItemRefreshInFlight;
    var l = AppL10n.current;
    if (_disposed) {
      return SettingsApplyResult.failure(l.statusAppExiting);
    }
    if (_loginItemBusy) {
      return SettingsApplyResult.failure(l.errorLoginItemBusy);
    }
    final current = _loginItemState;
    if (current == null) {
      return SettingsApplyResult.failure(l.errorLoginItemStatusUnread);
    }
    if (current.status == LoginItemStatus.unsupported ||
        current.status == LoginItemStatus.error) {
      return SettingsApplyResult.failure(
        current.localizedDetail(l) ??
            (current.status == LoginItemStatus.unsupported
                ? l.errorLoginItemUnsupported
                : l.errorLoginItemStatusError),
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
            detail: AppL10n.current.loginItemOperationFailed(
              '${requestError ?? error}',
            ),
          );
    }
    l = AppL10n.current;
    if (_disposed) {
      return SettingsApplyResult.failure(l.statusAppExiting);
    }

    _loginItemState = next;
    _loginItemBusy = false;
    notifyListeners();

    final detail =
        next.localizedDetail(l) ??
        (requested?.status == LoginItemStatus.error
            ? requested?.localizedDetail(l)
            : null) ??
        (requestError == null
            ? null
            : l.loginItemOperationFailed('$requestError'));
    if (next.status == LoginItemStatus.unsupported) {
      return SettingsApplyResult.failure(
        detail ?? l.errorLoginItemUnsupported,
      );
    }
    if (next.status == LoginItemStatus.error) {
      return SettingsApplyResult.failure(detail ?? l.errorLoginItemSetFailed);
    }
    if (next.isEnabled == enabled) {
      return SettingsApplyResult.success(
        enabled ? l.statusLoginItemEnabled : l.statusLoginItemDisabled,
      );
    }
    return SettingsApplyResult.failure(
      detail ??
          (enabled
              ? l.errorLoginItemNotEffective
              : l.errorLoginItemStillEnabled),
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
    if (_silentStart == value) {
      return SettingsApplyResult.success(AppL10n.current.statusSaved);
    }
    try {
      await _settingsLoaded;
    } catch (_) {
      // Loading already fell back to documented defaults; a later save may
      // still succeed.
    }
    if (_disposed) {
      return SettingsApplyResult.failure(AppL10n.current.statusAppExiting);
    }

    final previous = _silentStart;
    _silentStart = value;
    notifyListeners();
    try {
      await _persistSettings(strict: true);
    } catch (error) {
      _silentStart = previous;
      notifyListeners();
      return SettingsApplyResult.failure(
        AppL10n.current.errorSaveFailed('$error'),
      );
    }
    unawaited(_applyWindowPreferences(initial: false));
    return SettingsApplyResult.success(AppL10n.current.statusSaved);
  }

  /// Persists a close-behaviour change with the same rollback contract as
  /// [setSilentStart]. The native side caches it and uses it on the next close.
  Future<SettingsApplyResult> setHideOnClose(bool value) async {
    if (_hideOnClose == value) {
      return SettingsApplyResult.success(AppL10n.current.statusSaved);
    }
    try {
      await _settingsLoaded;
    } catch (_) {
      // See setSilentStart.
    }
    if (_disposed) {
      return SettingsApplyResult.failure(AppL10n.current.statusAppExiting);
    }

    final previous = _hideOnClose;
    _hideOnClose = value;
    notifyListeners();
    try {
      await _persistSettings(strict: true);
    } catch (error) {
      _hideOnClose = previous;
      notifyListeners();
      return SettingsApplyResult.failure(
        AppL10n.current.errorSaveFailed('$error'),
      );
    }
    unawaited(_applyWindowPreferences(initial: false));
    return SettingsApplyResult.success(AppL10n.current.statusSaved);
  }

  /// Language preference: applied in memory at once (the UI switches
  /// immediately), then strictly persisted; a failed write rolls back. The
  /// root binding listens to this notifier and applies the resolved locale.
  Future<SettingsApplyResult> setAppLocale(AppLocale value) async {
    if (_appLocale == value) {
      return SettingsApplyResult.success(AppL10n.current.statusSaved);
    }
    try {
      await _settingsLoaded;
    } catch (_) {
      // See setSilentStart.
    }
    if (_disposed) {
      return SettingsApplyResult.failure(AppL10n.current.statusAppExiting);
    }

    final previous = _appLocale;
    _appLocale = value;
    notifyListeners();
    try {
      await _persistSettings(strict: true);
    } catch (error) {
      _appLocale = previous;
      notifyListeners();
      return SettingsApplyResult.failure(
        AppL10n.current.errorSaveFailed('$error'),
      );
    }
    return SettingsApplyResult.success(AppL10n.current.statusSaved);
  }

  /// Appearance preference: applied in memory at once so the root theme
  /// switches immediately, then strictly persisted with rollback on failure.
  Future<SettingsApplyResult> setThemeMode(AppThemeMode value) async {
    if (_appThemeMode == value) {
      return SettingsApplyResult.success(AppL10n.current.statusSaved);
    }
    try {
      await _settingsLoaded;
    } catch (_) {
      // See setSilentStart.
    }
    if (_disposed) {
      return SettingsApplyResult.failure(AppL10n.current.statusAppExiting);
    }

    final previous = _appThemeMode;
    _appThemeMode = value;
    notifyListeners();
    try {
      await _persistSettings(strict: true);
    } catch (error) {
      _appThemeMode = previous;
      notifyListeners();
      return SettingsApplyResult.failure(
        AppL10n.current.errorSaveFailed('$error'),
      );
    }
    return SettingsApplyResult.success(AppL10n.current.statusSaved);
  }

  /// Background stream finalization can outlive a recorder disconnect after a
  /// long take; it must not keep the live page open once the device is gone.
  bool get isLiveSession => connected && (recording || realtimeState.active);

  final BleService _ble;
  final PersistedDeviceLoader _persistedDeviceLoader;
  final Duration recordingShortcutScanTimeout;

  /// How long `_startRecordChecked` waits for a fresh `device_info` before it
  /// gives up confirming that the device is idle (it then still starts, but
  /// without an `_AppTake`, so nothing is auto-deleted). Injectable for tests.
  final Duration deviceStartProbeTimeout;

  /// Bounded window [connect] waits for a fresh `device_info` packet to pass
  /// serial-number verification when reconnecting a saved unit with a known SN.
  final Duration reconnectSerialVerifyTimeout;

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

  /// Upper bound on the post-delete storage refresh state. After a device
  /// batch delete the storage line shows an updating label until fresh
  /// `device_info` arrives, or until this timeout clears it.
  final Duration deviceStorageRefreshTimeout;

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

  /// Test seam: see the constructor parameter. Production leaves this null.
  @visibleForTesting
  final Future<void> Function()? localFactsScanHook;

  /// Local clock used for the App-take start timestamp and for the local
  /// storage refresh throttle (via `_now`).
  ///
  /// Injectable so timestamp-boundary regressions (device fileIds are
  /// second-granular) and the refresh throttle can be tested deterministically.
  final DateTime Function() _now;

  late final Future<void> _settingsLoaded;
  late final Future<void> _takeIdentityLoaded;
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

  /// True once the persisted-device load settled (success or failure), or
  /// immediately when no persisted load was started. Ownership adoption waits
  /// for it so a legacy file is never attributed to the wrong recorder.
  bool _persistedDeviceSettled = false;

  /// Export provenance index: the persistent recording identity/version model.
  final ExportProvenanceIndex _exportProvenance;
  final bool _ownsExportProvenance;
  late final Future<void> _exportProvenanceLoaded;
  late final LocalExportPublisher _exportPublisher;

  /// Fresh-open epoch at which the live provenance record of each path was
  /// created or adopted. The epoch map identifies the take, so a null token is
  /// never compared with another null token.
  final Map<String, int> _liveRecordEpochs = <String, int>{};

  /// Paths whose live record already advanced its source version in the
  /// current active episode. Cleared on every inactive state so each resumed
  /// append episode bumps the version at most once.
  final Set<String> _resumedSourceBumpedPaths = <String>{};

  /// Log-once guard for the background pass suppressed by a failed index load.
  bool _provenanceAutoTransferSuppressedLogged = false;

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

  /// Control proof for [_restoredTake]: set when a resume plan names that
  /// take's file, cleared at every link boundary and when a restored identity
  /// is loaded.
  bool _restoredTakeControlProven = false;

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

  /// When non-null, consulted before a successful saved-profile test writes
  /// `verifiedAt` or clears failed health, and again inside the serialized
  /// post-test operation; returning false treats the response as stale, so no
  /// verification state changes. Read once when [testAsrProfile] starts.
  bool Function()? asrTestResponseGuard;

  /// Whether the active ASR profile is the bundled local transcription engine.
  bool get activeAsrIsLocalEngine {
    final profile = _asr.activeProfile;
    return profile != null && AsrLocalEngineProfile.matches(profile);
  }

  /// Human-readable display label for the active offline transcription
  /// model or service, or null when no ASR service is configured.
  String? get activeOfflineAsrLabel {
    if (!asrConfigured) return null;
    final l = AppL10n.current;
    final profile = _asr.activeProfile;
    if (profile != null) {
      if (AsrLocalEngineProfile.matches(profile)) {
        final modelId = AsrLocalEngineProfile.effectiveOfflineModelIdOf(
          profile,
        );
        final model = TranscriptionModelCatalog.byId(modelId);
        final displayName = model?.displayName ?? modelId;
        return l.detailOfflineModelHintLocal(displayName);
      }
      final label = profile.label.trim();
      if (label.isNotEmpty && label != profile.provider) return label;
      return switch (profile.provider) {
        AsrProviderIds.openAi => l.settingsAsrProviderOpenAi,
        AsrProviderIds.inference => l.settingsAsrProviderInference,
        AsrProviderIds.doubaoStream => l.settingsAsrProviderDoubao,
        AsrProviderIds.xfyunIat => l.settingsAsrProviderXfyunIat,
        AsrProviderIds.xfyunLfasr => l.settingsAsrProviderXfyunLfasr,
        AsrProviderIds.xfyunRtasr => l.settingsAsrProviderXfyunRtasr,
        _ => profile.provider,
      };
    }
    final model = _asr.settings.model.trim();
    return model.isNotEmpty ? model : l.settingsAsrProviderCustom;
  }

  /// 是否已配置可用的 ASR 服务地址。
  ///
  /// 与设置页的 `configured = _loaded && _settings.hasBaseUrl` 同义；刻意
  /// 不用 [asrEnabled]/`AsrSettings.enabled`（实时开关），否则「实时录音时
  /// 忘了开 ASR」的用户永远看不到本地转写入口。
  bool get asrConfigured {
    final profile = _asr.activeProfile;
    if (profile != null && AsrLocalEngineProfile.matches(profile)) {
      return AsrLocalEngineProfile.hasCatalogModel(profile);
    }
    if (profile != null && AsrProviderRegistry.byId(profile.provider) == null) {
      // Removed/unknown provider ids stay fail-closed even if an old base URL
      // or legacy settings file still carries an address.
      return false;
    }
    if (_asr.settings.hasBaseUrl) return true;
    if (profile == null) return false;
    final raw = profile.baseUrl.trim();
    // Hand-edited legacy rows with an invalid URL or the empty migrated
    // legacy placeholder stay unconfigured (fail-closed).
    if (raw.isNotEmpty && normalizedAsrBaseUrl(raw) == null) return false;
    final adapter = AsrProviderRegistry.byId(profile.provider);
    if (adapter?.capabilities.requiresBaseUrl ?? false) {
      return raw.isNotEmpty;
    }
    if (raw.isEmpty && profile.id == AsrProfileStoreLimits.legacyProfileId) {
      return false;
    }
    return true;
  }

  /// The running job that targets [path], matched by file id or exact path.
  LocalTranscriptionProgress? localTranscriptionFor(String path) {
    // Read the public getter so a test double can swap the narrow signal.
    final job = localTranscription.value;
    if (job == null) return null;
    return job.matches(fileId: ExportCatalog.fileIdFromPath(path), path: path)
        ? job
        : null;
  }

  /// Whether [reference] is still being transcribed: a local-file job targets
  /// it, or its ended live take is still waiting for the live ASR final.
  bool isTranscribingReference(RecordingReference reference) {
    final view = recordingView(reference);
    final path = view.path ?? reference.path;
    final fileId =
        view.reference.fileId ??
        reference.fileId ??
        (path == null ? null : fileIdFromPath(path));
    if (path != null && localTranscriptionFor(path) != null) return true;
    if (fileId != null) {
      final job = localTranscription.value;
      if (job != null && job.fileId == fileId) return true;
    }
    if (_pendingAsrFinals.isEmpty) return false;
    final sessionId =
        reference.sessionId ??
        view.reference.sessionId ??
        _sessionForReference(view.reference)?.id;
    for (final pending in _pendingAsrFinals.values) {
      if (fileId != null && pending.fileId != null && pending.fileId == fileId) {
        return true;
      }
      if (path != null && pending.path != null && pending.path == path) {
        return true;
      }
      if (sessionId != null &&
          pending.sessionId != null &&
          pending.sessionId == sessionId) {
        return true;
      }
    }
    return false;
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

  /// The app's own PCM listener state, attached to the bridge service in
  /// `main.dart` so a bind failure gates bridge health.
  ValueListenable<PcmTapState> get pcmTapState => _pcmTap.state;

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
  AppLocale _appLocale = AppLocale.system;
  AppThemeMode _appThemeMode = AppThemeMode.system;

  /// Start with only the menu-bar icon instead of opening the main window.
  bool get silentStart => _silentStart;

  /// Closing the main window hides it to the menu bar. When false the close
  /// button requests a normal app termination (with the usual safe shutdown).
  bool get hideOnClose => _hideOnClose;

  /// Persisted UI language preference (`system` / `zh` / `en`).
  AppLocale get appLocale => _appLocale;

  /// Persisted appearance preference (`system` / `light` / `dark`).
  AppThemeMode get appThemeMode => _appThemeMode;

  /// The Material [ThemeMode] matching [appThemeMode], consumed by the root
  /// `MaterialApp`.
  ThemeMode get themeMode => switch (_appThemeMode) {
    AppThemeMode.system => ThemeMode.system,
    AppThemeMode.light => ThemeMode.light,
    AppThemeMode.dark => ThemeMode.dark,
  };

  /// Last system-reported login-item state. Null until the settings page asks
  /// for it; never derived from a persisted intent.
  LoginItemState? _loginItemState;
  LoginItemState? get loginItemState => _loginItemState;

  /// Whether a visible status read or register/unregister request is in
  /// flight. The settings switch is disabled while true; a silent refresh
  /// keeps this false so the switch stays enabled and no busy row shows.
  bool _loginItemBusy = false;
  bool get loginItemBusy => _loginItemBusy && !_loginItemSilentRefresh;

  /// Whether the status read in flight is a silent refresh started by
  /// [refreshLoginItemStatus].
  bool _loginItemSilentRefresh = false;

  /// The silent status read a toggle waits for instead of being refused as
  /// busy; null when no silent read is in flight.
  Future<void>? _loginItemRefreshInFlight;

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

  /// Disk facts per local export path key (normalized absolute path); the
  /// completeness verdict is always recomputed from these (never cached).
  /// Pruned whenever the catalogue is rebuilt so a deleted/renamed/quarantined
  /// path cannot keep an entry.
  final Map<String, _LocalFileFacts> _localFileFacts = {};

  /// Remembered content fingerprints per path key (see
  /// [_checkLocalOwnershipRemembering]): which record's bytes a file of a
  /// given length and mtime was last proven to be, or not to be.
  final Map<String, _LocalOwnershipProof> _localOwnershipProofs = {};

  /// Per-directory metadata snapshots shared by every local-facts read entry,
  /// keyed by normalized directory path.
  final Map<String, _LocalDirSnapshot> _localDirSnapshots = {};
  int _localFactsReadGeneration = 0;
  final Set<String> _localFactsRecheckedCandidates = {};
  final Map<String, LocalCopyStatus> _localFactsReadVerdicts = {};
  final Map<String, LocalCopyStatus> _localFactsReadStatusByKey = {};
  final Map<String, Map<String, _LocalDirEntry?>> _localFactsReadStagedEntries =
      {};
  int _localFactsReadVerifyUsed = 0;
  bool _localFactsReadUnknown = false;

  /// Memoised raw path to its `(key, dir, base, id)` lookup.
  final Map<String, _LocalFactsPathLookup> _localFactsPathIndex = {};

  /// Verification budget per synchronous read entry.
  static const int _localFactsVerifyBudget = 256;

  /// Time-to-live of a successful reconciliation (and of a failed attempt
  /// while shown rows are unknown).
  static const Duration _localFactsReconcileTtl = Duration(seconds: 5);

  /// Entries processed between cooperative yields in the async scan and in
  /// the action-entry fresh pass.
  static const int _localFactsScanYieldEntries = 32;
  static const int _localFactsActionYieldEntries = 8;

  /// Shown keys processed between cooperative yields in the reconciliation
  /// pass's publish/notify tail.
  static const int _localFactsTailYieldEntries = 256;

  bool _localFactsReconcileRunning = false;
  bool _localFactsReconcileQueued = false;
  bool _localFactsReconcileScheduled = false;
  int _localFactsReconcileEpoch = 0;
  int _localFactsReconcileRunId = 0;
  Completer<void>? _localFactsReconcileDone;
  Completer<void>? _localFactsReconcileQueuedDone;

  /// Monotonic sequence bumped by every precise facts update and by every
  /// verification that stores rebuilt facts. A scan publish keeps updates
  /// whose sequence is newer than the scan start.
  int _localFactsPreciseSeq = 0;
  final Map<String, int> _localFactsPreciseSeqByPath = {};
  final Map<String, int> _localFactsDirPreciseSeq = {};
  final List<int> _localFactsActiveScanStarts = [];

  /// Monotonic scan ids so an older listing can never overwrite a newer scan's
  /// publish for the same directory.
  int _localFactsScanCounter = 0;
  final Map<String, int> _localFactsLatestScanId = {};
  final Map<String, int> _localFactsPublishedScanId = {};

  DateTime? _localFactsLastReconcileAt;
  DateTime? _localFactsLastReconcileAttemptAt;
  final Set<String> _localFactsReconcileErrorDirs = {};
  int _localFactsReconcileCount = 0;
  int _localFactsPreciseUpdateCount = 0;
  int _localWavHeaderSyncReadCount = 0;

  /// How many candidate paths actually reached a facts probe.
  ///
  /// Diagnostic for the device tab: one build must probe each candidate path
  /// once (and must not re-scan the inventory per row). Counted at the entry,
  /// before the verdict-map lookup, so a memoised replay still counts as a
  /// probe of that path.
  @visibleForTesting
  int get localFileFactsProbeCountForTesting => _localFileFactsProbeCount;
  int _localFileFactsProbeCount = 0;

  /// Number of per-file stat syscalls performed by the local-facts read path
  /// (cold snapshot builds, verifications and the sync re-list child stats).
  @visibleForTesting
  int get localFileStatCountForTesting => _localFileStatCount;
  int _localFileStatCount = 0;

  /// Number of directory stat calls performed by the local-facts read path.
  @visibleForTesting
  int get localDirStatCountForTesting => _localDirStatCount;
  int _localDirStatCount = 0;

  /// Drops all cached local facts and directory snapshots.
  @visibleForTesting
  void invalidateLocalFileFactsForTesting() => _invalidateAllLocalFacts();

  /// Test seam: abandons any in-flight local-facts reconciliation and runs one
  /// fresh full pass (await only outside FakeAsync in widget tests).
  @visibleForTesting
  Future<void> reconcileLocalFileFactsForTesting() =>
      _reconcileLocalFileFactsSeam();

  /// Number of completed local-facts reconciliation passes.
  @visibleForTesting
  int get localFactsReconcileCountForTesting => _localFactsReconcileCount;

  /// Number of precise local-facts update hook invocations.
  @visibleForTesting
  int get localFactsPreciseUpdateCountForTesting =>
      _localFactsPreciseUpdateCount;

  /// Number of synchronous WAV-header reads.
  @visibleForTesting
  int get localWavHeaderSyncReadCountForTesting =>
      _localWavHeaderSyncReadCount;

  /// Number of ownership checks made by the bounded read path and by the
  /// background passes. Each check may fingerprint the file once; a row whose
  /// check is remembered costs none.
  @visibleForTesting
  int get localOwnershipCheckCountForTesting => _localOwnershipCheckCount;
  int _localOwnershipCheckCount = 0;

  /// Number of export-directory listings started by the controller.
  ///
  /// Counted at the directory-listing sites that belong to the local export
  /// index and the explicit delete precheck; background WAV-cleanup scans are
  /// deliberately not included.
  @visibleForTesting
  int get exportDirectoryListCountForTesting => _exportDirectoryListCount;
  int _exportDirectoryListCount = 0;

  /// True while a local-facts reconciliation pass is scheduled or running.
  bool get localFileFactsPending =>
      _localFactsReconcileScheduled ||
      _localFactsReconcileRunning ||
      _localFactsReconcileQueued;

  /// Age at which a cached WAV header duration is re-read.
  ///
  /// length+mtime cannot detect a same-size, same-timestamp rewrite, so the
  /// parsed header gets its own short lifetime. A display read keeps
  /// answering from the cached header; the background reconciliation is what
  /// re-reads an aged header (never a synchronous open in a build). Delete
  /// confirmations bypass the cache entirely ([hasLocalExportCopyFresh]).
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

  /// Whether the live-start runner has no queued or in-flight attempt.
  @visibleForTesting
  bool get liveStartRunnerIdleForTesting => _liveStartRunning == null;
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
    if (!_ownershipMatchesCurrent(entry.deviceId)) return null;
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
    if (entry == null || !_ownershipMatchesCurrent(entry.deviceId)) {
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
        !_ownershipIdsMatch(identity.deviceSerial, entry.deviceId) ||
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
    // The manifest comes from the same verified inventory every automatic
    // delete relies on, never from `files`. This is an explicit request, so
    // make sure the device inventory is current before deciding.
    if (_verifiedManifestFor(fileId, notBefore: snapAt) == null) {
      await _awaitDeleteEvidenceInventory();
      if (_disposed) return const DeviceDeleteRecheckResult.unavailable();
    }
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
      devicePayloadBytes: _verifiedManifestFor(
        fileId,
        notBefore: snapAt,
      )?.payloadBytes,
      currentlyRecording: false,
      realtimeActive: false,
      fileIdWasPreExisting: snapFacts.fileIdWasPreExisting,
      identityUnproven: snapFacts.identityUnproven,
      localCopyOwned: _autoDeleteLocalCopyOwned(snapPath),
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
      if (current == null || !_ownershipMatchesCurrent(current.deviceId)) {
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
    if (after == null || !_ownershipMatchesCurrent(after.deviceId)) {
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
    final owner = deviceId ?? _currentOwnershipId;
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
  /// proven the outcome yet. [bytesReceived] is the local copy length the
  /// candidate claims; it defaults to 1 B, and a test that needs a whole-frame
  /// mirror passes it explicitly.
  @visibleForTesting
  void seedPendingDeviceDeleteForTesting({
    required int fileId,
    required String opusPath,
    bool deleteWritten = false,
    String? deviceId,
    Duration finalizedAtElapsed = Duration.zero,
    int bytesReceived = 1,
  }) {
    _pendingDeviceDeletes[fileId] = _DeleteCandidate(
      deviceId: deviceId ?? _currentOwnershipId,
      fileId: fileId,
      opusPath: opusPath,
      bytesReceived: bytesReceived,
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
      _beginDeviceActionScope(
        targetId == null
            ? null
            : ScannedDevice(id: targetId, name: targetId, rssi: 0),
      );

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
      deviceRefreshing: _deviceStorageRefreshing && connected,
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
    await _refreshWavStorage(force: forceWav);
    if (_disposed || generation != _localStorageUsageGeneration) return;
    _localExportBytesPaths = nextPaths;
    _liveStorageLength = nextLiveLength;
    _localExportBytes = total;
    notifyListeners();
  }

  Timer? _localStorageRefreshTimer;
  DateTime? _lastLocalStorageRefreshAt;

  /// Read-only dry-run for the cleanup sheet. Never deletes or writes markers.
  Future<WavCleanupPlan> prepareWavCleanup() async {
    final plan = await _scanWavCleanup(force: true);
    if (_disposed) return plan;
    // A gated plan carries no candidates, so it must not overwrite the strip's
    // real reclaimable size; an unblocked plan has the strip's numbers.
    if (plan.blockedReason == null) {
      _applyWavPlan(plan);
      notifyListeners();
    }
    return plan;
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
      _setError(blocked);
      notifyListeners();
      return WavCleanupOutcome(refusedReason: blocked.text(AppL10n.current));
    }
    if (plan.blockedReason != null) {
      return WavCleanupOutcome(refusedReason: plan.blockedReason);
    }
    if (plan.candidates.isEmpty) {
      return WavCleanupOutcome(
        refusedReason: AppL10n.current.wavCleanupNothingToClean,
      );
    }
    final selection = selectedWavFileIds;
    if (selection != null && selection.isEmpty) {
      return WavCleanupOutcome(
        refusedReason: AppL10n.current.errorWavCleanupNothingSelected,
      );
    }
    final requested = selection == null
        ? plan.candidates
        : _selectedCandidates(plan, selection);
    if (requested.isEmpty) {
      return WavCleanupOutcome(
        refusedReason: AppL10n.current.errorWavCleanupStale,
      );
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
        final reason = M.wavCleanupTranscriptUnreadable;
        _setError(reason);
        return WavCleanupOutcome(refusedReason: reason.text(AppL10n.current));
      }
      final valid = <WavCleanupCandidate>[];
      for (final candidate in requested) {
        final checked = await _verifyWavCandidateForDelete(candidate);
        if (checked.candidate != null) {
          valid.add(checked.candidate!);
        } else {
          failures.add(
            AppL10n.current.errorFileFailureLine(
              p.basename(candidate.wavPath),
              checked.failure ?? AppL10n.current.statusSkipped,
            ),
          );
        }
      }
      if (valid.isEmpty) {
        return WavCleanupOutcome(
          failed: failures,
          refusedReason: AppL10n.current.wavCleanupNothingToClean,
        );
      }

      // Copy (never move) path-sidecars to the Opus key first. The WAV keys
      // stay until the unlink succeeds, so a failed persistence leaves the
      // currently displayed WAV row unchanged.
      final textBefore = <String, String?>{};
      final segmentsBefore = <String, List<TranscriptSegment>?>{};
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
        final segments = transcriptSegmentsByPath[candidate.wavPath];
        if (segments != null) {
          segmentsBefore.putIfAbsent(
            candidate.opusPath,
            () => transcriptSegmentsByPath[candidate.opusPath],
          );
          transcriptSegmentsByPath[candidate.opusPath] = segments;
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
        for (final entry in segmentsBefore.entries) {
          final value = entry.value;
          if (value == null) {
            transcriptSegmentsByPath.remove(entry.key);
          } else {
            transcriptSegmentsByPath[entry.key] = value;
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
        final reason = M.wavCleanupTranscriptSaveFailed;
        _setError(reason);
        final reasonText = reason.text(AppL10n.current);
        return WavCleanupOutcome(
          failed: [...failures, reasonText],
          refusedReason: reasonText,
        );
      }

      final markers = await _wavMarkerStore();
      final preciseWavDirs = <String>{};
      for (final candidate in valid) {
        final checked = await _verifyWavCandidateForDelete(candidate);
        if (checked.candidate == null) {
          failures.add(
            AppL10n.current.errorFileFailureLine(
              p.basename(candidate.wavPath),
              checked.failure ?? AppL10n.current.statusSkipped,
            ),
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
          failures.add(
            AppL10n.current.errorFileFailureLine(
              p.basename(confirmed.wavPath),
              AppL10n.current.errorCleanupStateWriteFailed,
            ),
          );
          continue;
        }
        final again = await _verifyWavCandidateForDelete(confirmed);
        if (again.candidate == null) {
          await markers.remove(confirmed.fileId);
          failures.add(
            AppL10n.current.errorFileFailureLine(
              p.basename(confirmed.wavPath),
              again.failure ?? AppL10n.current.statusSkipped,
            ),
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
            return AppL10n.current.wavCleanupStateDeviceDeleteClaimed;
          }
          if (_isRecordingAudioLocked(confirmed.fileId, confirmed.wavPath) ||
              _isRecordingAudioLocked(confirmed.fileId, confirmed.opusPath)) {
            return AppL10n.current.errorRecordingInUse;
          }
          if (playingPath == confirmed.wavPath ||
              playingPath == confirmed.opusPath ||
              playingFileId == confirmed.fileId) {
            return AppL10n.current.statusPlaying;
          }
          try {
            await File(confirmed.wavPath).delete();
          } catch (error) {
            logAppError('WAV 清理删除失败 ${confirmed.wavPath}', error);
            return AppL10n.current.errorDeleteFailedRetry;
          }
          // The deleted WAV no longer exists; its provenance record is gone.
          _exportProvenance.forget(confirmed.wavPath);
          return null;
        });
        if (lockFailure != null) {
          await markers.remove(confirmed.fileId);
          failures.add(
            AppL10n.current.errorFileFailureLine(
              p.basename(confirmed.wavPath),
              lockFailure,
            ),
          );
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
        transcriptSegmentsByPath.remove(confirmed.wavPath);
        speakerAliasesByPath.remove(confirmed.wavPath);
        _localDurations.remove(confirmed.wavPath);
        _localFactsPreciseRemove(confirmed.wavPath);
        preciseWavDirs.add(
          p.dirname(p.normalize(p.absolute(confirmed.wavPath))),
        );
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

      if (preciseWavDirs.isNotEmpty) {
        _localFactsPreciseRefreshDirs(preciseWavDirs);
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
      _setStatus(
        failures.isEmpty
            ? M.wavCleanupSuccess(
                deleted,
                StorageSummary.formatBytes(freedBytes),
              )
            : M.wavCleanupPartialKept(deleted, failures.length),
      );
      _setErrorText(failures.isEmpty ? null : failures.join('\n'));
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
      return WavCleanupOutcome(refusedReason: blocked.text(AppL10n.current));
    }
    final List<WavCleanupEntry> entries;
    try {
      entries = await WavCleanup.entries(await _localExportDirectory());
    } catch (error) {
      logAppError('部分文件清理扫描失败', error);
      return WavCleanupOutcome(
        refusedReason: AppL10n.current.wavCleanupStateScanFailed,
      );
    }
    final candidates = WavCleanup.stalePartialEntries(entries, now: _now());
    if (candidates.isEmpty) {
      return WavCleanupOutcome(
        refusedReason: AppL10n.current.wavCleanupPartialEmpty,
      );
    }

    var deleted = 0;
    var freedBytes = 0;
    final failed = <String>[];
    final preciseDirs = <String>{};
    String? stopReason;
    for (final candidate in candidates) {
      // ── synchronous critical section: gate → statSync → deleteSync ──
      final currentBlocked = _wavCleanupBlockedReason();
      if (currentBlocked != null) {
        stopReason = currentBlocked.text(AppL10n.current);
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
            ? AppL10n.current.errorTransferBusyRetry
            : AppL10n.current.wavCleanupStatePreparingPlayback;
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
      // Attempt temps never carry a provenance record, but a stale record of
      // a vanished partial name must not outlive the file either.
      _exportProvenance.forget(candidate.path);
      _localFactsPreciseRemove(candidate.path);
      preciseDirs.add(p.dirname(p.normalize(p.absolute(candidate.path))));
      deleted++;
      freedBytes += candidate.bytes;
    }

    if (preciseDirs.isNotEmpty) _localFactsPreciseRefreshDirs(preciseDirs);
    if (deleted > 0) {
      _forceWavScanOnNextRefresh = true;
      await refreshLocalStorageUsage();
    }
    return WavCleanupOutcome(
      deleted: deleted,
      freedBytes: freedBytes,
      failed: failed,
      refusedReason: deleted == 0 && failed.isEmpty
          ? (stopReason ?? AppL10n.current.wavCleanupPartialEmpty)
          : null,
    );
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
      _wifiPrepareToken == null &&
      _wifiContinuePendingRun == null &&
      _wifiContinueBusyRun == null &&
      !_wifiResumeTransferRunning &&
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

  /// An active take whose token is a device/background token (negative) was
  /// started by the recorder button, not by this App.
  bool get isDeviceButtonTake {
    final token = _takeToken;
    return (recording || recordingPaused) && token != null && token < 0;
  }

  /// A live or paused take the App must not pause / resume / stop.
  bool get activeTakeReadOnly =>
      (recording || recordingPaused) && !canControlActiveTake;

  /// Whether the App may pause, resume or stop the take that is active now.
  ///
  /// Fail-closed: nothing is proven for a null or negative token, and an
  /// interrupted App take stays read-only until the device names its file again
  /// and the resume plan is re-decided for it.
  bool get canControlActiveTake {
    final token = _takeToken;
    if (recordingPaused) {
      // The App's own paused take: _appTake, the pause memo or the journal.
      return token != null && token > 0;
    }
    if (!recording) return false;
    // Nothing is proven for a null token; a negative token is a device take.
    if (token == null || token <= 0) return false;
    final take = _appTake;
    if (take != null) {
      return take.token == token && (!take.interrupted || take.controlProven);
    }
    final memo = _pausedAppTakeMemo;
    if (memo != null && memo.token == token) return memo.controlProven;
    final restored = _restoredTake;
    if (restored != null && restored.token == token) {
      return _restoredTakeControlProven;
    }
    return true; // probe-timeout App start
  }

  /// A proof belongs to the link that earned it.
  void _invalidateControlProof() {
    _appTake?.controlProven = false;
    _pausedAppTakeMemo?.controlProven = false;
    _restoredTakeControlProven = false;
  }

  /// Refuses a pause / resume / stop on a read-only take without side effects.
  void _refuseReadOnlyTake() {
    _setError(
      isDeviceButtonTake ? M.deviceTakeReadOnly : M.takeUnconfirmedReadOnly,
    );
    notifyListeners();
  }

  /// Deliberately not gated on [connected]: `pauseRecord` only needs the
  /// device to own a live take, and a link drop clears `recording` anyway.
  bool get canPauseRecording =>
      recording && !blocksRecordingControl && canControlActiveTake;

  bool get canResumeRecording =>
      connected &&
      recordingPaused &&
      !blocksRecordingControl &&
      canControlActiveTake;

  /// A queued start is cancellable: [stopRecord] drops it without writing
  /// `0x18/82 00` (there is no take to end) and reports 「已取消自动开始」.
  /// Without this the only exits were the queue timeout and a disconnect.
  bool get canStopRecording =>
      connected &&
      (recording || recordingPaused || deviceTakeMayBeOpen || _startQueued) &&
      !blocksRecordingControl &&
      !activeTakeReadOnly;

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

  final OpusPcmDecoder _pcmTapDecoder;
  final PcmTap _pcmTap;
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
  /// Recordings with an in-flight WAV conversion (or explicit export), keyed
  /// like [recordingView]. Reference-counted: a finalize conversion queued
  /// behind a slower pause-time conversion of the same recording must keep the
  /// lock held after the first one settles.
  final Map<String, int> _finalizingRecordings = {};

  /// Test seam for the split between "live transport still finalizing" and
  /// "finished take is only converting to WAV". No production caller marks a
  /// recording finalizing through this method.
  @visibleForTesting
  void debugSetRecordingFinalizing(String key, bool finalizing) {
    if (finalizing) {
      _finalizingRecordings[key] = 1;
    } else {
      _finalizingRecordings.remove(key);
    }
    notifyListeners();
  }

  /// Takes one hold on the WAV-conversion lock for [key]; paired with
  /// [_releaseFinalizingRecording].
  void _holdFinalizingRecording(String key) {
    _finalizingRecordings[key] = (_finalizingRecordings[key] ?? 0) + 1;
  }

  /// Releases one hold on [key]; the lock clears only when the last holder
  /// settles.
  void _releaseFinalizingRecording(String key) {
    final remaining = (_finalizingRecordings[key] ?? 0) - 1;
    if (remaining > 0) {
      _finalizingRecordings[key] = remaining;
    } else {
      _finalizingRecordings.remove(key);
    }
  }

  /// Whether a trailing realtime notify is still scheduled. Test seam only;
  /// production never observes the timer.
  @visibleForTesting
  bool get debugRealtimeNotifyTimerPending => _realtimeNotifyTail != null;

  Completer<bool>? _encryptCompleter;
  AppPhase phase = AppPhase.idle;
  bool _connected = false;

  /// Whether the link is up. Going down also drops any pending post-delete
  /// storage refresh: its `device_info` can no longer arrive on this link.
  bool get connected => _connected;
  set connected(bool value) {
    final wasConnected = _connected;
    _connected = value;
    if (wasConnected && !value) _clearDeviceStorageRefreshing();
  }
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

  /// Catalog-backed source of [statusMessage], when the current status came
  /// from [_setStatus]. Null for directly assigned legacy strings.
  UserMessage? _statusSource;
  UserMessage? _errorSource;
  StatusKind? _statusKind;
  String? _statusMessage;
  String? _errorMessage;

  /// Current status text in the active locale.
  ///
  /// Direct assignment is kept for existing tests and for copy that has not
  /// moved to the message catalog yet: it clears the catalog source and
  /// classifies the text into a [StatusKind] for structured control flow.
  String? get statusMessage => _statusMessage;
  set statusMessage(String? value) => _setStatusText(value);

  /// Current error text in the active locale.
  String? get errorMessage => _errorMessage;
  set errorMessage(String? value) => _setErrorText(value);

  /// Semantic category of [statusMessage], independent of the current locale.
  StatusKind? get statusKind => _statusKind;

  /// Legacy classifier for directly assigned status strings.
  static StatusKind? _legacyStatusKind(String? value) {
    if (value == null) return null;
    if (value.startsWith('正在准备设备')) return StatusKind.preparingDevice;
    if (value.startsWith('正在播放')) return StatusKind.playing;
    if (value.startsWith('正在准备播放')) return StatusKind.preparingPlayback;
    if (value.startsWith('正在获取录音列表')) return StatusKind.listingFiles;
    if (value == '录音中' || value.startsWith('录音中 · ')) {
      return StatusKind.recording;
    }
    return null;
  }

  /// Sets [statusMessage] from a catalog message that can be re-translated.
  void _setStatus(UserMessage? message) {
    _statusSource = message;
    _statusKind = message?.statusKind;
    _statusMessage = message?.text(AppL10n.current);
  }

  /// Sets [errorMessage] from a catalog message that can be re-translated.
  void _setError(UserMessage? message) {
    _errorSource = message;
    _errorMessage = message?.text(AppL10n.current);
  }

  /// Sets [statusMessage] from legacy copy, clearing any catalog source.
  void _setStatusText(String? value) {
    _statusSource = null;
    _statusKind = _legacyStatusKind(value);
    _statusMessage = value;
  }

  /// Sets [errorMessage] from legacy copy, clearing any catalog source.
  void _setErrorText(String? value) {
    _errorSource = null;
    _errorMessage = value;
  }

  _StatusSnapshot _captureStatus() => (
    source: _statusSource,
    kind: _statusKind,
    text: _statusMessage,
  );

  _ErrorSnapshot _captureError() => (
    source: _errorSource,
    text: _errorMessage,
  );

  _StatusSnapshot _statusSnapshotFor(UserMessage? message) => (
    source: message,
    kind: message?.statusKind,
    text: message?.text(AppL10n.current),
  );

  void _restoreStatus(_StatusSnapshot snapshot) {
    _statusSource = snapshot.source;
    _statusKind = snapshot.kind;
    _statusMessage = snapshot.source?.text(AppL10n.current) ?? snapshot.text;
  }

  void _restoreError(_ErrorSnapshot snapshot) {
    _errorSource = snapshot.source;
    _errorMessage = snapshot.source?.text(AppL10n.current) ?? snapshot.text;
  }

  /// Compares two status snapshots by message identity and arguments.
  ///
  /// Legacy snapshots without a catalog source fall back to exact text.
  bool _sameStatusSnapshot(_StatusSnapshot a, _StatusSnapshot b) {
    if (a.source != null && b.source != null) return a.source == b.source;
    return a.text == b.text;
  }

  /// Compares two error snapshots by message identity and arguments.
  ///
  /// Legacy snapshots without a catalog source fall back to exact text.
  bool _sameErrorSnapshot(_ErrorSnapshot a, _ErrorSnapshot b) {
    if (a.source != null && b.source != null) return a.source == b.source;
    return a.text == b.text;
  }

  /// Re-renders catalog-backed status/error text for the current locale.
  ///
  /// Only messages with a [UserMessage] source are re-rendered; directly
  /// assigned legacy strings keep their text. This never touches the device,
  /// recording, playback or export state. It always notifies once, even when
  /// neither message has a catalog source: the menu-bar snapshot is a
  /// read-time projection and relies on this notification to resend itself in
  /// the new locale.
  void retranslate() {
    if (_disposed) return;
    final l10n = AppL10n.current;
    final statusSource = _statusSource;
    if (statusSource != null) {
      _statusMessage = statusSource.text(l10n);
    }
    final errorSource = _errorSource;
    if (errorSource != null) {
      _errorMessage = errorSource.text(l10n);
    }
    notifyListeners();
  }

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

  /// Remembered normalised MAC per raw BLE device id (in-memory only; see
  /// [_rememberKnownMac]).
  final Map<String, String> _knownMacByRawId = <String, String>{};

  /// Dedupe keys (`"<from>>$to"`) of ownership migrations already started.
  final Set<String> _ownershipMigrationsStarted = <String>{};

  /// In-flight in-session ownership migrations (see
  /// [settleOwnershipMigrationsForTesting]).
  final Set<Future<void>> _ownershipMigrationFutures = <Future<void>>{};

  /// The device the current link/info belongs to.
  String? get _currentDeviceId => activeDevice?.id ?? lastKnownDevice?.id;

  /// Canonical (hardware-stable) ownership id of the active recorder:
  /// `mac:<normalised MAC>` when known, else the raw device id.
  String? get _currentOwnershipId =>
      _ownershipIdFor(activeDevice ?? lastKnownDevice);

  String? _ownershipIdFor(ScannedDevice? device) {
    if (device == null) return null;
    final mac =
        normalizeMacAddress(device.macAddress) ?? _knownMacByRawId[device.id];
    return mac == null ? device.id : '$canonicalMacPrefix$mac';
  }

  String? _ownershipIdForRawId(String? rawId) {
    if (rawId == null) return null;
    final remembered = _knownMacByRawId[rawId];
    if (remembered != null) return '$canonicalMacPrefix$remembered';
    for (final d in <ScannedDevice?>[
      activeDevice,
      lastKnownDevice,
      ...devices,
    ]) {
      if (d?.id == rawId) return _ownershipIdFor(d);
    }
    return rawId;
  }

  /// Whether [owner] names the same recorder as [_currentOwnershipId].
  ///
  /// Captured owner keys (delete candidates, claims, status entries, permits,
  /// inventories, transport observations) may predate a same-raw-id MAC learn
  /// (`<raw>` -> `mac:<M>`), so they resolve through [_ownershipIdForRawId]
  /// before comparing. Another recorder's key still fails every compare.
  bool _ownershipMatchesCurrent(String? owner) =>
      _ownershipIdForRawId(owner) == _currentOwnershipId;

  /// Whether [a] and [b] name the same recorder (both sides resolved).
  bool _ownershipIdsMatch(String? a, String? b) =>
      _ownershipIdForRawId(a) == _ownershipIdForRawId(b);

  /// Whether an owner-scoped take latch holds for the current recorder; a
  /// null entry is the unknown-owner wildcard.
  bool _takeLatchHoldsForCurrentDevice(Set<String?> owners) => owners.any(
    (id) => id == null || _ownershipIdForRawId(id) == _currentOwnershipId,
  );

  /// Removes the current recorder's resolved owner and the unknown-owner
  /// wildcard from an owner-scoped take latch.
  void _clearTakeLatchForCurrentDevice(Set<String?> owners) {
    owners.removeWhere(
      (id) => id == null || _ownershipIdForRawId(id) == _currentOwnershipId,
    );
  }

  /// Records the usable MAC of [device]'s raw id so a MAC-less
  /// advertisement under the same raw id cannot drop the known MAC or move
  /// the key back to the raw id.
  void _rememberKnownMac(ScannedDevice? device) {
    final mac = normalizeMacAddress(device?.macAddress);
    if (device != null && mac != null) _knownMacByRawId[device.id] = mac;
  }

  /// [d] carrying the remembered MAC when its own advertisement has none.
  ScannedDevice _withRememberedMac(ScannedDevice d) {
    if (normalizeMacAddress(d.macAddress) != null) return d;
    final mac = _knownMacByRawId[d.id];
    if (mac == null) return d;
    return ScannedDevice(
      id: d.id,
      name: d.name,
      rssi: d.rssi,
      advName: d.advName,
      productCode: d.productCode,
      serviceUuid: d.serviceUuid,
      macAddress: mac.toUpperCase(),
      deviceColor: d.deviceColor,
      channelId: d.channelId,
      isBoundAdvertised: d.isBoundAdvertised,
      isD3200: d.isD3200,
      manufacturerMark: d.manufacturerMark,
    );
  }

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

  /// True when the current device may still hold an App-started take after a
  /// drop. Scoped by owner so a flag left on device A never blocks device B.
  bool get deviceTakeMayBeOpen =>
      _takeLatchHoldsForCurrentDevice(_deviceTakeMayBeOpenDevices);

  /// The last reset/sync result, but only while it still belongs to the
  /// current device. A late ACK for device A never appears on device B.
  String? get currentDeviceActionMessage {
    final message = _deviceActionMessage;
    if (message == null) return null;
    final owner = _deviceActionMessageDeviceId;
    if (owner != null && _ownershipIdForRawId(owner) != _currentOwnershipId) {
      return null;
    }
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
    if (_errorMessage != message) return;
    _errorSource = null;
    _errorMessage = null;
    notifyListeners();
  }

  /// Shutdown may need a stop when a live take is known or an unresolved
  /// device-side take may still be open on the connected link.
  bool get shutdownMayNeedStop =>
      ((_appTakeStarted &&
              (recording ||
                  recordingPaused ||
                  (deviceTakeMayBeOpen && connected))) ||
          (_appDeviceTakeOpenForCurrentDevice &&
              (recording || recordingPaused || connected))) &&
      !activeTakeReadOnly;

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

  /// Serial number expected while reconnecting the saved unit. Populated from
  /// the saved device_info when [connect] targets the saved identity; a
  /// non-empty device_info SN that disagrees disconnects without overwriting
  /// the saved unit.
  String? _expectedReconnectSerial;
  bool _awaitingReconnectSerialVerification = false;
  Completer<bool>? _reconnectSerialVerificationCompleter;
  Future<void>? _serialMismatchTeardown;

  /// Saved identity captured before [connect] mutates the live device slots,
  /// restored if the reconnect fails serial verification.
  ScannedDevice? _connectSavedDeviceBackup;
  DeviceInfoModel? _connectSavedInfoBackup;
  String? _connectSavedInfoDeviceIdBackup;
  bool? _connectSavedBoundBackup;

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

  /// Paths whose bytes a colliding publish moved into `.quarantine/`.
  ///
  /// Their re-keyed duration/facts caches must survive the catalogue rebuilds
  /// that only list [exportedPaths]; without this the rebuild prunes the
  /// preserved recording's duration right after the publish hook restored it.
  final Set<String> _preservedExportPaths = {};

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
  _BleDownloadResult? _lastManualPullResult;
  bool _downloadAndTranscribeRunning = false;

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

  /// Serial batch offline transcription state.
  bool _batchTranscriptionRunning = false;
  bool _batchTranscriptionCancelRequested = false;

  /// Paused batch waiting for the user to approve its new destination or
  /// cancel the remaining items. In-memory only; see
  /// `recorder_controller/transcription_authorization.dart`.
  PendingTranscriptionApproval? _pendingTranscriptionApproval;

  /// True while [transcribeLocalExports] owns a serial batch transcription.
  bool get batchTranscriptionActive => _batchTranscriptionRunning;

  /// True after [cancelBatchTranscription] asked the running batch to stop.
  bool get batchTranscriptionCancelRequested =>
      _batchTranscriptionCancelRequested;

  // ── Unified batch task state ─────────────────────────────────────────────

  /// Serial batch delete progress coalesces into at most one leading and one
  /// trailing notify per window, the same shape as the Wi‑Fi progress
  /// throttle.
  static const Duration _batchTaskProgressNotifyInterval = Duration(
    milliseconds: 150,
  );
  BatchTaskSnapshot? _batchTask;
  Object? _batchTaskOwner;
  DateTime? _lastBatchTaskProgressNotifyAt;
  Timer? _batchTaskProgressNotifyTail;

  /// Whether a trailing batch-task progress notify is still scheduled. Test
  /// seam only; production never observes the timer.
  @visibleForTesting
  bool get debugBatchTaskProgressNotifyTimerPending =>
      _batchTaskProgressNotifyTail != null;

  /// Current controller-published batch task.
  ///
  /// Returns the stored delete snapshot first, then a `running` snapshot
  /// folded from the virtual [batchProgress] with its cancel flag, then a
  /// `preparing` snapshot while [bleBatchDownloadActive] or
  /// [batchTranscriptionActive] is true without progress, else null.
  BatchTaskSnapshot? get batchTask {
    final owned = _batchTask;
    if (owned != null) return owned;
    final progress = BatchTaskSnapshot.fromProgress(batchProgress);
    if (progress != null) {
      return progress.copyWith(
        cancelRequested: progress.kind == BatchTaskKind.bleDownload
            ? bleBatchDownloadCancelRequested
            : batchTranscriptionCancelRequested,
      );
    }
    if (bleBatchDownloadActive) {
      return BatchTaskSnapshot(
        kind: BatchTaskKind.bleDownload,
        phase: BatchTaskPhase.preparing,
        cancelRequested: bleBatchDownloadCancelRequested,
      );
    }
    if (batchTranscriptionActive) {
      return BatchTaskSnapshot(
        kind: BatchTaskKind.localTranscribe,
        phase: BatchTaskPhase.preparing,
        cancelRequested: batchTranscriptionCancelRequested,
      );
    }
    return null;
  }

  /// Takes the task slot for [token] and publishes [s] immediately.
  ///
  /// The only helper that takes ownership: a later batch of either kind
  /// replaces the stored task, and the earlier batch's later updates and
  /// clear become no-ops. Returns false after [dispose].
  bool _publishBatchTask(Object token, BatchTaskSnapshot s) {
    if (_disposed) return false;
    _batchTaskOwner = token;
    _batchTask = s;
    _batchTaskProgressNotifyTail?.cancel();
    _batchTaskProgressNotifyTail = null;
    _lastBatchTaskProgressNotifyAt = _now();
    notifyListeners();
    return !_disposed;
  }

  /// Stores [s] without notifying while [token] still owns the task. The
  /// caller's own [notifyListeners] delivers it.
  void _setBatchTask(Object token, BatchTaskSnapshot s) {
    if (_disposed || !identical(_batchTaskOwner, token)) return;
    _batchTask = s;
  }

  /// Republishes [s] immediately (cancelling any trailing tick) while [token]
  /// still owns the task.
  bool _publishBatchTaskNow(Object token, BatchTaskSnapshot s) {
    if (_disposed || !identical(_batchTaskOwner, token)) return false;
    _batchTask = s;
    _batchTaskProgressNotifyTail?.cancel();
    _batchTaskProgressNotifyTail = null;
    _lastBatchTaskProgressNotifyAt = _now();
    notifyListeners();
    return !_disposed;
  }

  /// Stores [s] and notifies with one leading + trailing notify per window
  /// while [token] still owns the task. Returns whether this call notified.
  bool _publishBatchTaskProgress(Object token, BatchTaskSnapshot s) {
    if (_disposed || !identical(_batchTaskOwner, token)) return false;
    _batchTask = s;
    final now = _now();
    final last = _lastBatchTaskProgressNotifyAt;
    if (last == null ||
        now.difference(last) >= _batchTaskProgressNotifyInterval) {
      _notifyBatchTaskProgressNow(now);
      return true;
    }
    _scheduleBatchTaskProgressNotifyTail(now);
    return false;
  }

  /// Publishes the latest task now and opens a trailing tick for the window.
  void _notifyBatchTaskProgressNow(DateTime now) {
    _batchTaskProgressNotifyTail?.cancel();
    _batchTaskProgressNotifyTail = null;
    _lastBatchTaskProgressNotifyAt = now;
    notifyListeners();
    _scheduleBatchTaskProgressNotifyTail(now);
  }

  /// Schedules the single trailing notify for a coalesced progress update.
  void _scheduleBatchTaskProgressNotifyTail(DateTime now) {
    if (_disposed || _batchTaskProgressNotifyTail != null) return;
    final last = _lastBatchTaskProgressNotifyAt;
    if (last == null) return;
    var delay = _batchTaskProgressNotifyInterval - now.difference(last);
    // `_now` is wall-clock injectable; clamp a rollback so the latest
    // progress still lands at most one interval late.
    if (delay > _batchTaskProgressNotifyInterval) {
      delay = _batchTaskProgressNotifyInterval;
    } else if (delay.isNegative) {
      delay = Duration.zero;
    }
    late final Timer timer;
    timer = Timer(delay, () {
      if (!identical(_batchTaskProgressNotifyTail, timer)) return;
      _batchTaskProgressNotifyTail = null;
      if (_disposed) return;
      _lastBatchTaskProgressNotifyAt = _now();
      notifyListeners();
    });
    _batchTaskProgressNotifyTail = timer;
  }

  /// Drops the task while [token] still owns it; never notifies.
  void _clearBatchTask(Object token) {
    if (!identical(_batchTaskOwner, token)) return;
    _batchTask = null;
    _batchTaskOwner = null;
    _batchTaskProgressNotifyTail?.cancel();
    _batchTaskProgressNotifyTail = null;
    _lastBatchTaskProgressNotifyAt = null;
  }

  bool _deviceStorageRefreshing = false;
  Timer? _deviceStorageRefreshTimer;

  /// Cancels the post-delete refresh timeout, drops the flag and optionally
  /// notifies so the storage line repaints without the updating label.
  void _clearDeviceStorageRefreshing({bool notify = false}) {
    _deviceStorageRefreshTimer?.cancel();
    _deviceStorageRefreshTimer = null;
    if (_deviceStorageRefreshing) _deviceStorageRefreshing = false;
    if (notify && !_disposed) notifyListeners();
  }

  /// Asks for fresh device info after a batch delete through the silent path
  /// ([refreshInfo(silent: true)], unchanged).
  ///
  /// Returns false without setting a flag when disconnected or disposed, and
  /// false when the request was refused, already answered during the await or
  /// threw (the error is logged, never rethrown: both callers drop the
  /// Future); true while the refresh is still pending. While true,
  /// [storageSummary] reports `deviceRefreshing == true`.
  Future<bool> refreshDeviceStorageAfterDelete() async {
    if (_disposed || !connected || !_ble.isConnected) return false;
    _deviceStorageRefreshing = true;
    _deviceStorageRefreshTimer?.cancel();
    _deviceStorageRefreshTimer = Timer(deviceStorageRefreshTimeout, () {
      if (!_disposed) _clearDeviceStorageRefreshing(notify: true);
    });
    // The storage card is built by the files body, and nothing else notifies
    // while the flag is set: paint the updating state before awaiting.
    if (!_disposed) notifyListeners();
    try {
      await refreshInfo(silent: true);
    } catch (error) {
      // Both callers drop this Future: a throwing refresh must surface in the
      // log, not as an uncaught zone error.
      logAppError('device storage refresh', error);
    } finally {
      if (!_silentDeviceInfoAwaiting) {
        _clearDeviceStorageRefreshing(notify: true);
      }
    }
    return _deviceStorageRefreshing;
  }

  /// path → last STT text for that local export.
  final Map<String, String> transcriptsByPath = {};

  /// fileId → STT text (device list + local).
  final Map<int, String> transcriptsByFileId = {};

  /// Local recording path → timestamped transcript segments, when available.
  final Map<String, List<TranscriptSegment>> transcriptSegmentsByPath = {};

  /// Device file id → timestamped transcript segments, when available.
  final Map<int, List<TranscriptSegment>> transcriptSegmentsByFileId = {};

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

  /// Structured per-file outcomes of the last Wi‑Fi transfer.
  List<WifiExportFileOutcome> wifiExportFileOutcomes = const [];

  int _wifiExportAttemptedCount = 0;
  int _wifiVerificationPasses = 0;
  _WifiVerification? _wifiVerification;
  int _wifiVerifyToken = 0;

  /// True while a finished transfer's files are still being verified.
  bool get wifiExportVerifying =>
      exportProgress.phase == ExportPhase.done && !wifiExportVerified;

  /// Pure summary of the last Wi‑Fi export result.
  WifiExportResultSummary get wifiExportResultSummary =>
      summarizeWifiExportResult(
        verified: wifiExportVerified,
        attemptedCount: _wifiExportAttemptedCount,
        savedPaths: wifiExportSavedPaths,
        rejectedPaths: wifiExportRejectedPaths,
        outcomes: wifiExportFileOutcomes,
        progress: exportProgress,
        restoreUnconfirmed: wifiHotspotRestoreUnconfirmed,
      );

  @visibleForTesting
  int get wifiExportVerificationPassCountForTesting => _wifiVerificationPasses;

  @visibleForTesting
  Future<WifiExportFileStatus?> localExportCopyProblemForTesting(
    OfflineFileEntry file,
    String path, {
    ({String? id})? device,
  }) => _localExportCopyProblem(file, path, device: device);

  @visibleForTesting
  Future<void> settleOwnershipMigrationsForTesting() async {
    try {
      await _persistedDeviceLoaded;
    } catch (_) {}
    while (_ownershipMigrationFutures.isNotEmpty) {
      await Future.wait(_ownershipMigrationFutures.toList());
    }
  }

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
        p == ExportPhase.closing ||
        p == ExportPhase.leaving;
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
  /// A row whose local state could not be decided within this read's
  /// verification budget counts as missing.
  List<OfflineFileEntry> get unexportedFiles {
    _beginLocalFactsRead();
    try {
      return files.where((f) => !_readLocalCopyExact(f)).toList();
    } finally {
      _finishLocalFactsRead();
      _maybeRequestLocalFactsReconcile(legacy: true);
    }
  }

  List<OfflineFileEntry> get selectedUnexportedFiles {
    _beginLocalFactsRead();
    try {
      return selectedFiles.where((f) => !_readLocalCopyExact(f)).toList();
    } finally {
      _finishLocalFactsRead();
      _maybeRequestLocalFactsReconcile(legacy: true);
    }
  }

  /// Local-copy status of every row in [files] for one synchronous read.
  ///
  /// The first candidate that is an exact copy decides the row; otherwise any
  /// undecided candidate leaves the row unknown, and the rest are missing by
  /// definition. One verification budget is shared by the whole view. An
  /// expired success time-to-live requests one background reconciliation that
  /// is never awaited here.
  LocalCopyView localCopyView() {
    _beginLocalFactsRead();
    try {
      final statuses = <int, LocalCopyStatus>{};
      final missing = <OfflineFileEntry>[];
      var unknown = 0;
      for (final file in files) {
        final fileId = file.fileId;
        if (statuses.containsKey(fileId)) continue;
        final status = _readLocalCopyStatus(file);
        statuses[fileId] = status;
        if (status == LocalCopyStatus.missing) missing.add(file);
        if (status == LocalCopyStatus.unknown) unknown++;
      }
      return LocalCopyView._parts(
        Map<int, LocalCopyStatus>.unmodifiable(statuses),
        List<OfflineFileEntry>.unmodifiable(missing),
        unknown,
      );
    } finally {
      _finishLocalFactsRead();
      _maybeRequestLocalFactsReconcile(legacy: false);
    }
  }

  /// Local-copy status of one inventory [file] in its own read entry.
  LocalCopyStatus localCopyStatusFor(OfflineFileEntry file) {
    _beginLocalFactsRead();
    try {
      return _readLocalCopyStatus(file);
    } finally {
      _finishLocalFactsRead();
      _maybeRequestLocalFactsReconcile(legacy: false);
    }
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
      _setStatus(M.checkingBluetooth);
      notifyListeners();
    }
    try {
      final saved = bound ? lastKnownDevice : null;
      if (saved != null && await _ble.isD3200ConnectedToSystem(saved.id)) {
        if (superseded()) return;
        if (!preserveOutcome) {
          _setStatus(M.restoringConnection(saved.displayName));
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
          _setStatus(M.checkingBluetooth);
          notifyListeners();
        }
      }
      await _ble.startScan(timeout: _bleScanTimeout);
      if (superseded()) return;
      if (!preserveOutcome) {
        _setStatus(M.scanningSoundcore);
        notifyListeners();
      }
      if (!connected && phase == AppPhase.scanning) {
        // The native scan stops when the timeout elapses, but startScan()
        // returns as soon as scanning begins. Mirror that timeout in
        // controller state so the UI cannot remain stuck on a dead scan.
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
        _setErrorText(bleErrorText(e));
        phase = AppPhase.idle;
        statusMessage = null;
      }
      // A failed scan start (BT off, permission denied, adapter unavailable)
      // used to end the ladder: the 30 s scan timeout is never armed and no
      // reconnect timer exists yet, so a bound device would wait for a manual
      // entry point forever. Re-arm the same ladder with its own retry text.
      _scheduleBoundReconnect(retryReason: M.retryReasonScanStartFailed);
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
    _setStatus(
      devices.isEmpty && adsSeen > 0 ? M.scanAdsSeen(adsSeen) : null,
    );
    notifyListeners();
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

  /// Restarts the bound-device reconnect ladder at its first (2 s) step.
  ///
  /// Only user entry points call this — opening or refreshing the scan sheet,
  /// picking a device there, and the menu scan / connect / start-recording
  /// rows. Each of them is an explicit "try now", so the following automatic
  /// retry must not inherit a 5 min wait. Automatic paths (the reconnect timer
  /// callback, cold start, Wi-Fi export recovery) must NOT call it: resetting
  /// inside [startScan] itself would pin the ladder at 2 s forever.
  void resetScanBackoff() => _resetBoundReconnectBackoff();

  Future<void> connect(ScannedDevice d) async {
    // Single-flight: ignore extra taps while connecting (or BLE layer busy).
    if (phase == AppPhase.connecting || _ble.isConnecting) {
      _setStatus(M.connecting);
      notifyListeners();
      return;
    }

    // Ownership: record this advertisement's MAC under its raw id and carry
    // a remembered MAC so every later use of `d` stays on the canonical
    // key.
    _rememberKnownMac(d);
    d = _withRememberedMac(d);

    final blocked = _connectBlockedReason(d);
    if (blocked != null) {
      if (_recordingShortcutPending) {
        _failRecordingShortcut(blocked);
      } else {
        _setError(blocked);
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

    // Capture the saved unit before this attempt overwrites the live slots.
    // Reconnecting that exact identity must match its saved serial number; a
    // different/unknown peripheral has no saved SN to verify against.
    final savedDeviceBeforeConnect = lastKnownDevice;
    final savedInfoBeforeConnect = lastKnownInfo;
    final savedInfoOwnerBeforeConnect = _lastKnownInfoDeviceId;
    final savedBoundBeforeConnect = bound;
    final expectedSerial = sameRecorderDevice(d, savedDeviceBeforeConnect)
        ? _savedSerialFor(savedDeviceBeforeConnect)
        : null;
    _expectedReconnectSerial = expectedSerial;
    _awaitingReconnectSerialVerification = expectedSerial != null;
    _reconnectSerialVerificationCompleter = null;
    _serialMismatchTeardown = null;
    _connectSavedDeviceBackup = savedDeviceBeforeConnect;
    _connectSavedInfoBackup = savedInfoBeforeConnect;
    _connectSavedInfoDeviceIdBackup = savedInfoOwnerBeforeConnect;
    _connectSavedBoundBackup = savedBoundBeforeConnect;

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
      _wire.failAll(StateError(AppL10n.current.errorConnectionSwitched));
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

    _beginDeviceActionScope(d);
    _scanTimeoutTimer?.cancel();
    errorMessage = null;
    activeDevice = d;
    unawaited(_refreshPendingWifiExport());
    phase = AppPhase.connecting;
    _setStatus(M.connectingTo(d.displayName));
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
        if (!_ble.isConnected) {
          throw StateError(AppL10n.current.errorConnectionNotKept);
        }
        var verifiedFreshInfo = false;
        if (expectedSerial != null) {
          // Hold `AppPhase.connecting` and `connected = false` until a fresh
          // `device_info` packet verifies the serial number. Neither
          // `lastKnownDevice`, `bound_device.json`, `syncTime`, ECDH,
          // shortcuts, `listFiles`, auto-realtime nor auto-delete may run
          // against an unverified peripheral.
          final verifyCompleter = Completer<bool>();
          _reconnectSerialVerificationCompleter = verifyCompleter;
          _acceptDeviceInfo = true;
          await Future<void>.delayed(const Duration(milliseconds: 300));
          if (attemptEpoch != _connectAttemptEpoch || _disposed) {
            final teardown = _serialMismatchTeardown;
            if (teardown != null) await teardown;
            return;
          }
          if (!_ble.isConnected) {
            throw StateError(AppL10n.current.errorConnectionNotKept);
          }
          await _writeWire(
            DeviceCommands.getDeviceInfo(),
            wireClass: WireClass.interactive,
          );
          if (attemptEpoch != _connectAttemptEpoch || _disposed) {
            final teardown = _serialMismatchTeardown;
            if (teardown != null) await teardown;
            return;
          }
          bool? verified;
          try {
            verified = await verifyCompleter.future.timeout(
              reconnectSerialVerifyTimeout,
            );
          } on TimeoutException {
            verified = null;
          }
          if (identical(_reconnectSerialVerificationCompleter, verifyCompleter)) {
            _reconnectSerialVerificationCompleter = null;
          }
          _awaitingReconnectSerialVerification = false;
          if (verified == false ||
              attemptEpoch != _connectAttemptEpoch ||
              _disposed) {
            connected = false;
            final teardown = _serialMismatchTeardown;
            if (teardown != null) await teardown;
            return;
          }
          if (verified == null) {
            // Timed out waiting for fresh device_info: fail closed without
            // publishing `connected = true` or overwriting the saved unit.
            _acceptDeviceInfo = false;
            _expectedReconnectSerial = null;
            if (_connectSavedDeviceBackup != null) {
              lastKnownDevice = _connectSavedDeviceBackup;
              activeDevice = _connectSavedDeviceBackup;
              unawaited(_refreshPendingWifiExport());
            }
            lastKnownInfo = _connectSavedInfoBackup;
            _lastKnownInfoDeviceId = _connectSavedInfoDeviceIdBackup;
            if (_connectSavedBoundBackup != null) {
              bound = _connectSavedBoundBackup!;
            }
            try {
              await _ble.disconnect();
            } catch (_) {}
            throw TimeoutException(
              'device_info serial verification timeout',
              reconnectSerialVerifyTimeout,
            );
          }
          if (!_ble.isConnected) {
            throw StateError(AppL10n.current.errorConnectionNotKept);
          }
          verifiedFreshInfo = true;
        }
        // Ownership migration runs only after the serial gate passed (no
        // saved serial armed, or a fresh device_info matched it).
        if (expectedSerial == null || verifiedFreshInfo) {
          if (normalizeMacAddress(d.macAddress) != null) {
            _startOwnershipMigration(d.id, d);
            final saved = savedDeviceBeforeConnect;
            if (saved != null &&
                sameRecorderDevice(d, saved) &&
                saved.id != d.id) {
              _startOwnershipMigration(saved.id, d);
            }
          }
        }
        connected = true;
        phase = AppPhase.ready;
        _setStatus(M.connected);
        lastKnownDevice = d;
        _acceptDeviceInfo = true;
        // D3200 treats the first successful GATT connection as ownership:
        // after connecting it stops discoverable advertising to other hosts
        // even when no separate bind command was sent. Persist that observed
        // device state so only this exact recorder is eligible for automatic
        // reconnection.
        bound = true;
        if (verifiedFreshInfo && info != null) {
          lastKnownInfo = info;
          _lastKnownInfoDeviceId = d.id;
          _observeBatteryPercent(info!.battery, d.id);
        }
        _scheduleDevicePersist();
        notifyListeners();
        if (verifiedFreshInfo) {
          if (info?.recordingKnown == true) {
            final deviceRecording = info!.recording;
            if (!deviceRecording) _clearDeviceTakeMayBeOpenForCurrentDevice();
            if (deviceRecording != recording) {
              _applyRecordStatus(deviceRecording ? 1 : 0, source: 'device_info');
            }
          }
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          if (_connectChainSuperseded(attemptEpoch)) return;
          await refreshInfo();
          if (_connectChainSuperseded(attemptEpoch)) return;
          await Future<void>.delayed(const Duration(milliseconds: 400));
          if (_connectChainSuperseded(attemptEpoch)) return;
        }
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
          _setStatus(M.shortcutNotStarted);
          if (shortcutFailure == null) {
            _setError(M.cannotStartRecording);
          } else {
            _setErrorText(shortcutFailure);
          }
          notifyListeners();
        } else if (shortcutResult == true && recording) {
          _setStatus(M.recording);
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
        _setErrorText(connectionError);
        phase = AppPhase.idle;
        statusMessage = null;
        // Keep lastKnownDevice if we had one from a prior session.
        activeDevice = lastKnownDevice;
        unawaited(_refreshPendingWifiExport());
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
      if (attemptEpoch == _connectAttemptEpoch) {
        _awaitingReconnectSerialVerification = false;
        final verify = _reconnectSerialVerificationCompleter;
        _reconnectSerialVerificationCompleter = null;
        if (verify != null && !verify.isCompleted) verify.complete(false);
      }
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
      _setError(blocked);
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
      _setError(M.deviceNotInScan);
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
      _setError(M.noSavedDevice);
      notifyListeners();
      return;
    }
    await connectDeviceById(saved.id);
  }

  Future<void> disconnect() async {
    if (recording || recordingPaused) {
      _setError(M.disconnectBlockedRecording);
      notifyListeners();
      return;
    }
    if (deviceTakeMayBeOpen) {
      _setError(M.deviceStillRecordingDisconnect);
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
    _invalidateControlProof();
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
    _awaitingReconnectSerialVerification = false;
    _expectedReconnectSerial = null;
    final verify = _reconnectSerialVerificationCompleter;
    _reconnectSerialVerificationCompleter = null;
    if (verify != null && !verify.isCompleted) verify.complete(false);
    _connectionEpoch++;
    // Invalidate the in-flight connect chain and handshake: their continuations
    // must neither publish `connected = true` nor restore `ready` after this
    // teardown. Completing the handshake immediately avoids leaving its callers
    // on the full timeout.
    _connectAttemptEpoch++;
    _activeConnectAttemptEpoch = null;
    connected = false;
    _resetEncryptSessionForNewLink();
    _wire.failAll(StateError(AppL10n.current.onboardConnectLost));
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
    // `_quiesce()` sets phase=connecting first. Also terminate any paused ASR
    // session whose realtime transport already settled before teardown.
    final teardownToken =
        realtimeState.takeToken ?? _appTake?.token ?? _takeToken;
    final teardownFileId =
        realtimeState.fileId ??
        (teardownToken != null && teardownToken != 0
            ? _resolveFileIdForTakeToken(teardownToken)
            : null);
    final teardownPath =
        realtimeState.path ??
        (teardownFileId != null ? localPathsByFileId[teardownFileId] : null) ??
        _currentRecording?.path;
    if (!realtimeState.active) {
      _stopAsrForDisconnectedLink(
        takeToken: teardownToken,
        fileId: teardownFileId,
        path: teardownPath,
      );
    }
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
    unawaited(_refreshPendingWifiExport());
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

  /// Menu/Device-page entry point: the recording guard lives in [disconnect]
  /// so both call sites share one message.
  Future<void> disconnectDevice() => disconnect();

  /// Display name for Device tab (live or last known).
  String get displayDeviceName =>
      activeDevice?.displayName ??
      lastKnownDevice?.displayName ??
      AppL10n.current.navDevice;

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
    await _send(DeviceCommands.getDeviceInfo(), label: M.gettingDeviceInfo);
  }

  Timer? _batteryPollTimer;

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
        label: M.syncingClock,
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

  // The atomic journal write fsyncs a temp file and copies/renames `.bak`;
  // under concurrent CI disk load it can exceed 150 ms. Keep the start
  // write-ahead flush bounded without giving up on a slow disk.
  static const Duration _takeIdentityWriteBudget = Duration(seconds: 1);

  Future<void> pauseRecord() async {
    if (!recording) {
      _setStatus(M.noActiveRecording);
      notifyListeners();
      return;
    }
    if (!canControlActiveTake) {
      _refuseReadOnlyTake();
      return;
    }
    final sent = await _sendChecked(
      DeviceCommands.pauseRecord(),
      label: M.pausingRecording,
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
      _setStatus(M.noPausedRecording);
      notifyListeners();
      return;
    }
    if (!canControlActiveTake) {
      _refuseReadOnlyTake();
      return;
    }
    if (blocksRecordingControl) {
      _setError(M.deviceBusyLater);
      notifyListeners();
      return;
    }
    if (_resumeInFlight) return;
    _resumeInFlight = true;
    final hadActiveLiveStreamBeforeResume =
        realtimeState.active && _liveStartRunning == null;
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
        label: M.resumingRecording,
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
      if (pinned != null && pinned.token == _takeToken) {
        pinned.controlProven = true;
      }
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
      if (!rearmed) {
        if (hadActiveLiveStreamBeforeResume && realtimeState.active) {
          await _realtime.finalizeForResume();
          if (!_startAckGateLive(gate)) {
            _preserveUncertainAppStartOnWire(gate, sent: true);
            if (identical(_resumeHint, hint)) _resumeHint = null;
            return;
          }
          if (realtimeState.active && !_realtime.state.active) {
            _onRealtimeState(_realtime.state);
          }
          if (pinned != null && _appTake == null) {
            pinned.appStopRequested = false;
            _appTake = pinned;
          }
          _appTakeStarted = true;
          _resumeHint ??= hint;
        }
      } else if (identical(_resumeHint, hint)) {
        _resumeHint = null;
      }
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

  /// Ends the current take. Payload `00` is a real stop on D3200 firmware
  /// 04.92: the device answers with a status-0 frame (and finalizes the file).
  Future<void> stopRecord() async {
    if ((recording || recordingPaused) && !canControlActiveTake) {
      _refuseReadOnlyTake();
      return;
    }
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
      _setStatus(wasQueued ? M.autoStartCancelled : M.noActiveRecording);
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
      label: M.stoppingRecording,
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
      _takeLatchHoldsForCurrentDevice(_appDeviceTakeOpenDevices);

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
  /// This is the only source of a device file manifest for an automatic
  /// delete (see `_verifiedManifestFor`): the generation must have started
  /// after the candidate's `done`, on the same recorder and link. `1A/0E`
  /// single pages and direct `files` assignments never update it: they carry
  /// no request time, so they cannot prove the device listed the file after
  /// the take ended.
  _FreshInventory? _lastFreshInventory;

  /// An inventory generation requested for a held auto-delete candidate
  /// (`deleteConfirmEvidence`) has not settled yet.
  Future<void>? _deleteEvidenceInventoryInFlight;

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
        // Wi-Fi export preparation owns the inventory while it re-verifies
        // targets; a new list run could rewrite `files` mid-selection.
        _wifiPrepareToken != null ||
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

  Future<void> listFiles() async {
    final run = await _beginFileListRun('listFiles', coalesce: true);
    if (run == null) return;
    // Preserve the old contract: callers only wait for the request write.
    await run.firstWrite;
  }

  /// Auto-refresh offline file inventory when the Files tab is shown.
  /// Skips if disconnected, mid-export, or already busy on the wire.
  Future<void> refreshFilesOnTabEnter() async {
    if (!connected) return;
    if (isExporting || needsWifiJoin) return;
    if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
    await listFiles();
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
      _setError(M.blockedWaitForSave);
      notifyListeners();
      return;
    }
    // A dropped App take may still be open on the device; downloading could
    // read the live file and its id cannot be matched to the unknown take.
    if (deviceTakeMayBeOpen) {
      _setError(M.blockedTakeUnknown);
      notifyListeners();
      return;
    }
    if (!connected || !_ble.isConnected) {
      _setError(M.connectBleFirst);
      notifyListeners();
      return;
    }
    if (!canDownloadOverBle) {
      _setError(M.blockedTransferBusy);
      notifyListeners();
      return;
    }

    _manualPullActive = true;
    _manualPullCancelRequested = false;
    _lastManualPullResult = null;
    // An explicit download is the user's retry: the id becomes eligible for
    // the background pass again, and a previous cancellation no longer
    // suppresses it.
    _userCancelledExportIds.remove(file.fileId);
    var cancelled = false;
    try {
      final result = await _downloadFileOverBleCore(file);
      _lastManualPullResult = result;
      cancelled = result == _BleDownloadResult.cancelled;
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
      final blockedMessage = _bleBatchBlockMessage(blocked);
      final blockedText = blockedMessage.text(AppL10n.current);
      _setError(blockedMessage);
      notifyListeners();
      return BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [for (final id in requested) (fileId: id, reason: blockedText)],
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
    _setStatus(M.batchDownloadPreparing);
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
          failedReasons[id] = AppL10n.current.errorRecordingNotFoundRefresh;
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
        _setStatus(M.batchDownloading(i + 1, pending.length, file.title));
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
          failedReasons[file.fileId] = _bleBatchStopMessage(
            stop,
          ).text(AppL10n.current);
          remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
          _setError(_bleBatchStopFailure(stop));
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
            failedReasons[file.fileId] =
                AppL10n.current.errorConnectionInterrupted;
            remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
            _setError(M.batchDownloadStoppedDisconnected);
            break batchLoop;
          case _BleDownloadResult.recordingInUse:
            failedReasons[file.fileId] = AppL10n.current.errorRecordingInUse;
            remainingSet.addAll(pending.skip(i).map((entry) => entry.fileId));
            _setError(M.batchDownloadStoppedRecordingInUse);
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
            failedReasons[file.fileId] = stop == null
                ? AppL10n.current.errorDownloadCancelled
                : _bleBatchStopMessage(stop).text(AppL10n.current);
            remainingSet.add(file.fileId);
            if (stop != null) {
              remainingSet.addAll(
                pending.skip(i + 1).map((entry) => entry.fileId),
              );
              _setError(_bleBatchStopFailure(stop));
              break batchLoop;
            }
          case _BleDownloadResult.failed:
            final stop = _bleBatchStopReason();
            failedReasons[file.fileId] = stop == null
                ? AppL10n.current.statusDownloadFailed
                : _bleBatchStopMessage(stop).text(AppL10n.current);
            remainingSet.add(file.fileId);
            if (stop != null) {
              remainingSet.addAll(
                pending.skip(i + 1).map((entry) => entry.fileId),
              );
              _setError(_bleBatchStopFailure(stop));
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
      if (_batchProgress?.kind == BatchProgressKind.bleDownload) {
        _batchProgress = null;
      }
      _bleDownloadProgress = null;
      _bleBatchCancelRequested = false;
      _bleBatchDownloadRunning = false;
      downloadingFileId = null;
      if (cancelled) {
        _setStatus(M.batchDownloadStopped);
        errorMessage = null;
      } else if (remainingSet.isNotEmpty) {
        _setStatus(
          M.batchDownloadedPartial(downloaded, remainingSet.length),
        );
        if (errorMessage == null) {
          _setError(M.batchDownloadIncomplete(remainingSet.length));
        }
      } else if (downloaded > 0) {
        _setStatus(M.batchDownloaded(downloaded));
      } else if (skipped > 0) {
        _setStatus(M.selectedHaveLocalCopy);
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
      return (
        audios: 0,
        transcripts: 0,
        failed: [AppL10n.current.errorDestinationNotWritable],
      );
    }

    for (final path in paths.toSet()) {
      final source = File(path);
      final name = p.basename(path);
      final products = <String>[];
      try {
        _requireFinishedRecording(path);
        if (name.endsWith('.opus.bin')) {
          failed.add(
            AppL10n.current.errorFileFailureLine(
              name,
              AppL10n.current.errorEncryptedFileCannotExport,
            ),
          );
          continue;
        }
        if (!await source.exists()) {
          throw StateError(AppL10n.current.errorRecordingFileMissing);
        }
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
              throw StateError(AppL10n.current.batchRenameFileExists);
            }
            if (wantsTranscript) {
              final textTarget = File(
                p.join(destination.path, '$baseStem.txt'),
              );
              if (!await _reserveExclusive(textTarget)) {
                throw StateError(AppL10n.current.batchRenameFileExists);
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
        if (target == null) {
          throw StateError(AppL10n.current.batchRenameFileExists);
        }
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
        failed.add(
          AppL10n.current.errorFileFailureLine(
            name,
            AppL10n.current.detailSaveError,
          ),
        );
      }
    }

    _setStatus(
      failed.isEmpty
          ? M.savedCopies(audios, transcripts)
          : M.savedCopiesWithFailures(audios, failed.length),
    );
    _setErrorText(failed.isEmpty ? null : failed.join('\n'));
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
          failed.add(
            AppL10n.current.errorFileFailureLine(
              name,
              AppL10n.current.errorEncryptedFileCannotExport,
            ),
          );
          continue;
        }
        final stem = _audioStem(name);
        if (name.endsWith('.opus')) {
          final oggPath = p.join(sidecarDir.path, '$stem.ogg');
          try {
            await OggOpus.writePlayableTo(path, oggPath);
          } catch (_) {
            failed.add(
              AppL10n.current.errorFileFailureLine(
                name,
                AppL10n.current.errorPlayableFileFailed,
              ),
            );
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
          failed.add(
            AppL10n.current.errorFileFailureLine(
              name,
              AppL10n.current.errorWriteTranscriptFailed,
            ),
          );
          continue;
        }
        created.add(sidecar.path);
        result.add(sidecar.path);
      }

      if (failed.isNotEmpty) throw LocalSharePreparationException(failed);
      if (result.isEmpty) {
        throw StateError(AppL10n.current.errorRecordingFileMissing);
      }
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

  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final selected = paths.toSet();
    // First synchronous action: snapshot the id-keyed (and preferred-path)
    // transcript state before any refusal gate or await, so a same-id survivor
    // can be restored if a late ASR write lands while this delete is in flight.
    final transcriptDeleteSnapshot = _snapshotTranscriptStateForDelete(selected);
    // D24: an export / Wi‑Fi session / auto transfer / BLE pull owns the
    // catalog and the wire. Refuse the whole batch before touching any file.
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      _setError(mutationBlocked);
      notifyListeners();
      final reason = mutationBlocked.text(AppL10n.current);
      return (
        deleted: 0,
        failed: [
          for (final path in selected)
            AppL10n.current.errorFileFailureLine(p.basename(path), reason),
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
        transcribingFailures.add(
          AppL10n.current.errorFileFailureLine(p.basename(path), reason),
        );
      }
    }
    if (transcribingFailures.isNotEmpty) {
      _setError(M.transcriptionInProgress);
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
            AppL10n.current.errorFileFailureLine(
              p.basename(path),
              AppL10n.current.libraryBlockedTakeUnknown,
            ),
      ];
      if (unknownFailures.isNotEmpty) {
        _setError(M.blockedTakeUnknown);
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
        lockedFailures.add(
          AppL10n.current.errorFileFailureLine(
            p.basename(path),
            AppL10n.current.errorDeleteAfterSave,
          ),
        );
      }
    }
    if (lockedFailures.isNotEmpty) {
      _setError(M.deleteAfterSave);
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
    final deletePendingReason = M.deviceDeleteConfirming;
    bool hasWrittenDelete() => selectedIds.any(
      (id) => _pendingDeviceDeletes[id]?.deleteWritten ?? false,
    );
    if (hasWrittenDelete()) {
      _setError(deletePendingReason);
      notifyListeners();
      final reason = deletePendingReason.text(AppL10n.current);
      return (
        deleted: 0,
        failed: [
          for (final path in selected)
            AppL10n.current.errorFileFailureLine(p.basename(path), reason),
        ],
      );
    }
    final removed = <String>{};
    // Successful selected deletions: the candidates each one removed and the
    // per-id split used by the deferred id-keyed transcript decision and the
    // catalogue remainder.
    final cleanedBySelectedPath = <String, List<String>>{};
    final deletedByPathId = <int, Set<String>>{};
    final cleanedById = <int, Set<String>>{};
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
    // still counted a success. Every selected parent directory is therefore
    // drained and mode-checked once for the whole batch, and that listing is
    // indexed by file id and stem so each selected path resolves its complete
    // same-recording candidate set without listing the directory again. If
    // any check fails, the batch cannot remove the selected files: nothing is
    // unlinked, no claim is revoked and no transcript/catalog entry changes.
    // An unlistable or missing directory is likewise a whole-batch refusal.
    final inaccessibleExportDirReason = M.localDirInaccessible;
    final logicalPathsByPath = <String, Set<String>>{};
    // On-disk supported same-id paths seen by the listing, per id: a sibling
    // that survives its deleted preferred row becomes the id's row again.
    final sameIdSupportedById = <int, Set<String>>{};
    try {
      // Group the selection by parent directory in first-seen order: one
      // listing and one mode check per distinct directory for the whole
      // batch, keeping the selected order inside each group.
      final selectedByDir = <String, List<String>>{};
      for (final path in selected) {
        selectedByDir.putIfAbsent(p.dirname(path), () => <String>[]).add(path);
      }
      for (final group in selectedByDir.entries) {
        final dirPath = group.key;
        final dirSelected = group.value;
        final entryPaths = await _listExportDirectoryForDelete(dirPath);
        final deleteIndex = _buildExportDirDeleteIndex(dirPath, entryPaths);
        final mergedSameIdIds = <int>{};
        for (final path in dirSelected) {
          final id = ExportCatalog.fileIdFromPath(path);
          final resolved = _resolveLogicalPathsForExplicitDelete(
            path,
            id,
            dirPath,
            deleteIndex,
          );
          logicalPathsByPath[path] = resolved.candidates;
          // Every selected path of the same id resolves the same listing set;
          // merge it once per id so many selected paths in one directory stay
          // linear in the listing size.
          if (id != null && mergedSameIdIds.add(id)) {
            sameIdSupportedById
                .putIfAbsent(id, () => <String>{})
                .addAll(resolved.sameIdSupported);
          }
        }
      }
    } on PathNotFoundException catch (error) {
      // The parent directory (or the row itself) is gone: this is a stale
      // catalogue entry, not a permission problem the user could repair.
      final missingExportReason = M.fileGoneRefresh;
      stderr.writeln(
        '[MicMode] explicit delete refused: local export no longer exists '
        '(${error.path}); no file or claim was changed',
      );
      _setError(missingExportReason);
      notifyListeners();
      final reason = missingExportReason.text(AppL10n.current);
      return (
        deleted: 0,
        failed: [
          for (final path in selected)
            AppL10n.current.errorFileFailureLine(p.basename(path), reason),
        ],
      );
    } on FileSystemException catch (error) {
      // The refusal names the failing check: a mode-check refusal keeps the
      // historical write/search wording, while a listing failure (mode
      // 0300/0100, a non-directory path, any other list error) is reported as
      // "cannot be listed".
      final notWritable = error is _ExportDirectoryNotWritableException;
      stderr.writeln(
        notWritable
            ? '[MicMode] explicit delete refused: local export directory is '
                  'not writable/searchable (write/search permission): '
                  '${error.message}; no file or claim was changed'
            : '[MicMode] explicit delete refused: local export directory '
                  'cannot be listed (${error.message}); no file or claim was '
                  'changed',
      );
      _setError(inaccessibleExportDirReason);
      notifyListeners();
      final reason = inaccessibleExportDirReason.text(AppL10n.current);
      return (
        deleted: 0,
        failed: [
          for (final path in selected)
            AppL10n.current.errorFileFailureLine(p.basename(path), reason),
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
    final selectedList = selected.toList(growable: false);
    final token = Object();
    final lockFuture = _withDeviceDeleteLock<UserMessage?>(() async {
      if (hasWrittenDelete()) return deletePendingReason;

      // The per-candidate cleanup forgets every removed path, including the
      // selected path itself. Keep the identities the selected paths had at
      // delete time for the deferred id-keyed decision below.
      final selectedIdentities = <String, int>{
        for (final path in selected) path: _exportIdentityOfPath(path),
      };
      final preciseDirs = <String>{};
      final actuallyDeleted = <String>{};

      for (var i = 0; i < selectedList.length; i++) {
        final path = selectedList[i];
        if (selected.length >= 2) {
          _publishBatchTaskProgress(
            token,
            BatchTaskSnapshot(
              kind: BatchTaskKind.localDelete,
              phase: BatchTaskPhase.running,
              index: i + 1,
              total: selected.length,
            ),
          );
        }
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
            var deletedNow = false;
            try {
              if (kDebugMode) {
                final gate = RecorderController.debugDeleteBeforeUnlinkGate;
                if (gate != null) await gate(candidate);
              }
              await File(candidate).delete();
              deletedNow = true;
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
            if (deletedNow) actuallyDeleted.add(candidate);
            cleanedCandidates.add(candidate);
          }
          // Only a path whose every logical candidate was removed (or already
          // gone) drops its path-keyed state. Any failure above skips this
          // block, so a surviving file keeps its transcript, duration and
          // cache. Tombstones stay path-only here: the id-keyed keys are
          // decided for the whole batch after every selected path resolved.
          for (final candidate in cleanedCandidates) {
            transcriptsByPath.remove(candidate);
            transcriptSegmentsByPath.remove(candidate);
            speakerAliasesByPath.remove(candidate);
            _localDurations.remove(candidate);
            final lookup = _localFactsPathOf(candidate);
            final snapshot = _localDirSnapshots[lookup.dir];
            final known =
                _localFileFacts.containsKey(lookup.key) ||
                (snapshot != null && snapshot.entries.containsKey(lookup.base));
            if (actuallyDeleted.contains(candidate) || known) {
              _localFactsPreciseRemove(candidate);
              preciseDirs.add(lookup.dir);
            }
            _wavArtifactEpochs.remove(candidate);
            _transcriptMetadata.remove('path:$candidate');
            _recordingTranslations.remove('path:$candidate');
            if (_transcriptsLoadPending) {
              _transcriptDeletedPaths.add(candidate);
              _transcriptDeletedMetadataKeys.add('path:$candidate');
              _transcriptDeletedTranslationKeys.add('path:$candidate');
            }
            _exportProvenance.forget(candidate);
          }
          cleanedBySelectedPath[path] = cleanedCandidates;
          if (id != null) {
            deletedByPathId.putIfAbsent(id, () => <String>{}).add(path);
            cleanedById
                .putIfAbsent(id, () => <String>{})
                .addAll(cleanedCandidates);
          } else {
            final cleanedSet = cleanedCandidates.toSet();
            _recordingSessions.removeWhere(
              (_, session) =>
                  session.path != null && cleanedSet.contains(session.path),
            );
          }
          removed.add(path);
          deleted++;
        } catch (error) {
          failedSelectedPaths.add(path);
          if (id != null) failedIds.add(id);
          failed.add(
            AppL10n.current.errorFileFailureLine(
              p.basename(path),
              AppL10n.current.errorDeleteFailedRetry,
            ),
          );
        }
      }
      // One event-path stamp refresh per affected directory covers the whole
      // batch, so the next read reuses the snapshot without re-listing.
      if (preciseDirs.isNotEmpty) _localFactsPreciseRefreshDirs(preciseDirs);
      // Per-id deferred transcript decision: id-keyed state survives only when
      // a surviving same-id path of a different recording still needs it.
      // Any failed selected path of the id keeps the id-keyed state untouched
      // (fail closed). This whole pass is synchronous: the transcript
      // revocation must be in place before any later await opens a window for
      // a late ASR write.
      final markerRemovalIds = <int>[];
      for (final entry in deletedByPathId.entries) {
        final id = entry.key;
        if (failedIds.contains(id)) continue;
        final removedSelectedPaths = entry.value;
        final deletedCandidates = cleanedById[id] ?? const <String>{};
        // The catalogue keeps one row per id, so a same-id sibling of another
        // recording (e.g. `<id>_old.opus`) can survive on disk without a row.
        // The reconcile below lists that surviving sibling as the id's row
        // again, so it counts as a survivor for the id-keyed decision too.
        final survivors = <String>{
          for (final q in exportedPaths)
            if (ExportCatalog.fileIdFromPath(q) == id) q,
          ...?sameIdSupportedById[id],
        }.where(
          (q) =>
              !deletedCandidates.contains(q) &&
              !removedSelectedPaths.contains(q),
        );
        final keepId = survivors.any(
          (q) => removedSelectedPaths.any((selectedPath) {
            final stem = _exportStemForName(p.basename(q), id) ?? '';
            return (selectedIdentities[selectedPath] ?? 0) !=
                _exportStemIdentity(p.dirname(q), stem);
          }),
        );
        if (keepId) {
          // Only sessions whose path was actually deleted leave; everything
          // else keyed by the id stays for the surviving recording.
          _recordingSessions.removeWhere(
            (_, session) =>
                session.path != null &&
                (deletedCandidates.contains(session.path) ||
                    removedSelectedPaths.contains(session.path)),
          );
          _revokeTranscriptsForKeepIdDelete(
            id: id,
            deletedPaths: deletedCandidates,
            snapshot: transcriptDeleteSnapshot[id],
          );
          continue;
        }
        _tombstoneTranscriptFileId(id);
        transcriptsByFileId.remove(id);
        transcriptSegmentsByFileId.remove(id);
        speakerAliasesByFileId.remove(id);
        _transcriptMetadata.remove('file:$id');
        _recordingTranslations.remove('file:$id');
        _wavCleanupLabels.remove(id);
        _recordingSessions.removeWhere(
          (_, session) =>
              session.fileId == id ||
              (session.path != null &&
                  (deletedCandidates.contains(session.path) ||
                      ExportCatalog.fileIdFromPath(session.path!) == id)),
        );
        _revokeTranscriptsForDeletedId(
          id: id,
          deletedPaths: deletedCandidates,
        );
        markerRemovalIds.add(id);
      }
      // A deleted local export must not leave a marker that could later
      // suppress conversion for this id. The marker store is async, so the
      // removal runs after the synchronous revoke pass above.
      for (final id in markerRemovalIds) {
        try {
          await (await _wavMarkerStore()).remove(id);
        } catch (error) {
          debugPrint('[Exports] wav cleanup marker removal failed for $id: '
              '${error.runtimeType}');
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
    if (selected.length >= 2) {
      _publishBatchTask(
        token,
        BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: selected.length,
        ),
      );
    }
    try {
      final refusal = await lockFuture;
      if (refusal != null) {
        _setError(refusal);
        notifyListeners();
        final reason = refusal.text(AppL10n.current);
        return (
          deleted: 0,
          failed: [
            for (final path in selected)
              AppL10n.current.errorFileFailureLine(p.basename(path), reason),
          ],
        );
      }

      final alsoRemoved = <String>{
        for (final candidates in cleanedBySelectedPath.values) ...candidates,
      };
      final remaining = exportedPaths.where((path) {
        // A failed selected row must stay listed, and it does not license
        // dropping its siblings: only an id whose selected paths all succeeded
        // disappears as a whole (the catalogue keeps one preferred row per id).
        if (failedSelectedPaths.contains(path)) return true;
        if (removed.contains(path)) return false;
        final id = ExportCatalog.fileIdFromPath(path);
        if (id != null && failedIds.contains(id)) return true;
        // Every candidate a successful deletion removed leaves the catalogue;
        // a surviving same-id sibling of another recording stays listed.
        if (alsoRemoved.contains(path)) return false;
        return true;
      }).toList();
      // A surviving on-disk same-id sibling (such as `<id>_old.opus`) becomes
      // the id's row again once the deleted path was its preferred entry.
      final remainingSet = remaining.toSet();
      for (final id in deletedByPathId.keys) {
        if (failedIds.contains(id)) continue;
        for (final candidate in sameIdSupportedById[id] ?? const <String>{}) {
          if (remainingSet.contains(candidate)) continue;
          if (alsoRemoved.contains(candidate)) continue;
          if (removed.contains(candidate)) continue;
          if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
              FileSystemEntityType.file) {
            remainingSet.add(candidate);
            remaining.add(candidate);
          }
        }
      }
      _replaceExportedPaths(remaining);
      // A user delete must show up in the storage strip at once, not after the
      // throttle window. Kept outside `_replaceExportedPaths`: the batch rename
      // walks it per item and an immediate refresh there would be O(n²).
      _scheduleLocalStorageRefresh(immediate: true);
      if (expandedLocalPath != null && selected.contains(expandedLocalPath)) {
        expandedLocalPath = null;
      }
      await _persistTranscripts();
      _setStatus(
        failed.isEmpty
            ? M.deletedLocal(deleted)
            : M.deletedWithFailures(deleted, failed.length),
      );
      _setErrorText(failed.isEmpty ? null : failed.join('\n'));
      notifyListeners();
      return (deleted: deleted, failed: failed);
    } finally {
      _clearBatchTask(token);
    }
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
    final result = await _renameLocalExportCoreDetailed(
      path,
      label,
      persist: persist,
    );
    return (newPath: result.newPath, failure: result.failure);
  }

  /// [renameLocalExportCore] plus the structured failure category.
  ///
  /// Callers that must branch on why a rename failed (for example the
  /// single-rename copy for an active take) read [BatchRenameFailureKind]
  /// instead of comparing the human-readable failure text.
  Future<({String? newPath, String? failure, BatchRenameFailureKind kind})>
  _renameLocalExportCoreDetailed(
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
      return (
        newPath: null,
        failure: transcribing,
        kind: BatchRenameFailureKind.other,
      );
    }
    if (_isRecordingAudioLocked(ExportCatalog.fileIdFromPath(path), path)) {
      return (
        newPath: null,
        failure: AppL10n.current.errorRecordingInUse,
        kind: BatchRenameFailureKind.recordingInUse,
      );
    }
    final source = File(path);
    if (!await source.exists()) {
      return (
        newPath: null,
        failure: AppL10n.current.errorFileNotFound,
        kind: BatchRenameFailureKind.other,
      );
    }
    if (targetPath == path) {
      return (
        newPath: path,
        failure: null,
        kind: BatchRenameFailureKind.other,
      );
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
          return (
            newPath: null,
            failure: AppL10n.current.batchRenameFileExists,
            kind: BatchRenameFailureKind.other,
          );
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
      return (
        newPath: null,
        failure: renameFailure,
        kind: BatchRenameFailureKind.other,
      );
    }

    // The sidecar cache still carries the old stem. It is regenerable, so a
    // best-effort delete is safer than a second no-replace reservation that
    // could fail after the main rename already succeeded.
    await _deleteStaleSidecarsForRename(
      p.dirname(targetPath),
      p.basename(path),
    );
    // The renamed file keeps its recording identity and version at its new
    // path; records of deleted sidecars no longer describe a file on disk.
    _exportProvenance.renamePath(path, targetPath);

    // The filesystem operation succeeded; from here on only in-memory maps
    // move (no rollback is possible or attempted).
    _recordTranscriptRename(path, targetPath);
    final transcript = transcriptsByPath.remove(path);
    if (transcript != null) transcriptsByPath[targetPath] = transcript;
    final segments = transcriptSegmentsByPath.remove(path);
    if (segments != null) transcriptSegmentsByPath[targetPath] = segments;
    final aliases = speakerAliasesByPath.remove(path);
    if (aliases != null) speakerAliasesByPath[targetPath] = aliases;
    for (final session in _recordingSessions.values) {
      if (session.path == path) session.path = targetPath;
    }
    final cachedDuration = _localDurations.remove(path);
    if (cachedDuration != null) _localDurations[targetPath] = cachedDuration;
    final renamedPaths = exportedPaths
        .map((item) => item == path ? targetPath : item)
        .toList();
    _replaceExportedPaths(renamedPaths);
    if (expandedLocalPath == path) expandedLocalPath = targetPath;

    if (persist) await _persistTranscripts();
    return (
      newPath: targetPath,
      failure: null,
      kind: BatchRenameFailureKind.other,
    );
  }

  Future<String> renameLocalExport(String path, String label) async {
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      _setError(mutationBlocked);
      notifyListeners();
      throw StateError(mutationBlocked.text(AppL10n.current));
    }

    final result = await _renameLocalExportCoreDetailed(
      path,
      label,
      persist: true,
    );
    final failure = result.failure;
    if (failure != null) {
      // Keep the established single-rename copy for an active take; the batch
      // result model uses the more direct `录音正在使用`.
      if (result.kind == BatchRenameFailureKind.recordingInUse) {
        throw StateError(M.errorSaveThenRetry.text(AppL10n.current));
      }
      throw StateError(failure);
    }
    final targetPath = result.newPath!;
    if (targetPath == path) return path;

    _setStatus(M.renamedTo(p.basename(targetPath)));
    errorMessage = null;
    _scheduleLocalStorageRefresh(immediate: true);
    notifyListeners();
    return targetPath;
  }

  /// Exports the raw `.opus` at [path] as a derived WAV on explicit request.
  ///
  /// Unlike the automatic paths this is never gated by [autoGenerateWav]: the
  /// user asked for exactly this file. The recording is locked through the
  /// existing [_finalizingRecordings] lock before the first await, so delete,
  /// rename, playback, reset and WAV cleanup keep their fail-closed checks
  /// while the conversion runs. The raw `.opus` is read-only here; a failed
  /// conversion leaves it registered and playable.
  Future<String> exportLocalAsWav(String path) async {
    final mutationBlocked = _localMutationBlockedReason;
    if (mutationBlocked != null) {
      _setError(mutationBlocked);
      notifyListeners();
      throw StateError(mutationBlocked.text(AppL10n.current));
    }
    if (!path.endsWith('.opus')) {
      throw StateError(M.exportWavFailed.text(AppL10n.current));
    }
    final id = ExportCatalog.fileIdFromPath(path);
    if (_isRecordingAudioLocked(id, path)) {
      throw StateError(M.errorSaveThenRetry.text(AppL10n.current));
    }
    final key = _recordingKey(fileId: id, path: path);
    _holdFinalizingRecording(key);
    notifyListeners();
    try {
      if (!await File(path).exists()) {
        throw StateError(AppL10n.current.errorFileNotFound);
      }
      final produced = await _convertExportToWav(path);
      if (produced == path) {
        // _convertExportToWav logged the cause and left its fixed playback
        // reason in errorMessage; replace it with this action's copy.
        _setError(M.exportWavFailed);
        notifyListeners();
        throw StateError(M.exportWavFailed.text(AppL10n.current));
      }
      _setStatus(M.wavExported(p.basename(produced)));
      if (_errorSource == M.exportWavFailed ||
          (_errorSource == null && errorMessage == '无法导出 WAV，请重试')) {
        _setErrorText(null);
      }
      notifyListeners();
      return produced;
    } finally {
      _releaseFinalizingRecording(key);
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
      _setError(mutationBlocked);
      notifyListeners();
      final reason = mutationBlocked.text(AppL10n.current);
      return BatchRenameOutcome(
        renamed: 0,
        unchanged: 0,
        failed: [
          for (final item in items)
            BatchRenameFailure(
              path: item.path,
              label: item.label,
              reason: reason,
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
            reason: perItemBlocked.text(AppL10n.current),
          ),
        );
        onProgress?.call(index + 1, items.length);
        continue;
      }

      final result = await _renameLocalExportCoreDetailed(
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
            kind: result.kind,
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

    final failedCount = failed.length;
    final UserMessage summary;
    if (renamed > 0) {
      if (unchanged > 0) {
        summary = failedCount > 0
            ? M.renameSummaryAll(renamed, unchanged, failedCount)
            : M.renameSummaryRenamedUnchanged(renamed, unchanged);
      } else {
        summary = failedCount > 0
            ? M.renamedWithFailures(renamed, failedCount)
            : M.renamedCount(renamed);
      }
    } else if (unchanged > 0) {
      summary = failedCount > 0
          ? M.renameUnchangedFailed(unchanged, failedCount)
          : M.renameUnchanged(unchanged);
    } else if (failedCount > 0) {
      summary = M.renameFailed(failedCount);
    } else {
      summary = M.nothingToRename;
    }
    _setStatus(summary);
    _setErrorText(
      failed.isEmpty
          ? null
          : failed
                .map(
                  (item) => AppL10n.current.errorFileFailureLine(
                    p.basename(item.path),
                    item.reason,
                  ),
                )
                .join('\n'),
    );
    notifyListeners();
    return BatchRenameOutcome(
      renamed: renamed,
      unchanged: unchanged,
      failed: failed,
      newPaths: newPaths,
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
      _setError(M.autoTransferBusy);
      notifyListeners();
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.busy,
      );
    }
    // Same early window for the serial batch: it owns the link for the whole
    // run, not only for its current id (`fileId == downloadingFileId` below
    // cannot cover the preparation or the other ids).
    if (_bleBatchDownloadRunning) {
      _setError(M.batchDownloadBusy);
      notifyListeners();
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.busy,
      );
    }
    // The unknown take may be this very row (or any row): no id is safe to
    // delete until a probe/stop resolves the device state.
    if (deviceTakeMayBeOpen) {
      _setError(M.blockedTakeUnknown);
      notifyListeners();
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.locked,
      );
    }
    if (_hasUnboundPausedTake ||
        _isRecordingAudioLocked(fileId, localPathFor(fileId)) ||
        fileId == downloadingFileId ||
        fileId == _autoDownloadingFileId ||
        isExporting) {
      _setError(M.deleteAfterSave);
      notifyListeners();
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.locked,
      );
    }
    if (!connected || !_ble.isConnected) {
      _setError(M.notConnected);
      notifyListeners();
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.notConnected,
      );
    }

    deletingDeviceFileIds.add(fileId);
    _deviceDeleteConfirmationDepth++;
    phase = AppPhase.busy;
    _setStatus(M.deletingFiles);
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
      _setStatus(M.autoTransferBusy);
      _setError(M.autoTransferBusy);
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
      _setStatus(M.batchDownloadBusy);
      _setError(M.batchDownloadBusy);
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
      _setStatus(M.deleteUnavailable);
      _setError(M.deleteAfterSave);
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
      _setStatus(M.deleteUnavailable);
      _setError(M.deleteAfterSave);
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
      _setError(
        lockedIds.isEmpty ? M.notConnected : M.notConnectedDeleteAfterSave,
      );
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
    final token = Object();
    _publishBatchTask(
      token,
      BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: ids.length,
      ),
    );
    try {
      _setStatus(M.deletingProgress(1, ids.length));
      notifyListeners();

      // Locked ids never reach the wire; they keep their `locked` result so
      // the batch stays a partial success instead of dropping them silently.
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
          _setBatchTask(
            token,
            BatchTaskSnapshot(
              kind: BatchTaskKind.deviceDelete,
              phase: BatchTaskPhase.running,
              index: i + 1,
              total: ids.length,
            ),
          );
          _setStatus(M.deletingProgress(i + 1, ids.length));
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
        _publishBatchTaskNow(
          token,
          const BatchTaskSnapshot(
            kind: BatchTaskKind.deviceDelete,
            phase: BatchTaskPhase.verifying,
          ),
        );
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
      _setStatus(
        deletedIds.isNotEmpty
            ? M.deletedDeviceCount(deletedIds.length)
            : M.deleteResultUnconfirmed,
      );
      _setError(
        lockedIds.isNotEmpty
            ? M.deleteAfterSave
            : (failedIds.isNotEmpty
                  ? M.deleteUnconfirmedRefresh(failedIds.length)
                  : null),
      );
      notifyListeners();
      return DeviceDeleteBatchOutcome(
        deleted: deletedIds.length,
        failed: failedIds,
        results: <DeviceDeleteOutcome>[
          for (final id in [...ids, ...lockedIds]) outcomes[id]!,
        ],
      );
    } finally {
      _clearBatchTask(token);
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
  ///
  /// A candidate held because no verified inventory lists its file asks the
  /// device for one in that pass. An explicit retry should come back with an
  /// answer rather than park the candidate again, so the inventory is awaited
  /// and the pass runs once more on its result — the awaited generation
  /// re-arms the *timed* flush, which an explicit retry must not wait for.
  Future<void> retryPendingDeviceDeletes() async {
    if (!connected || !_ble.isConnected) return;
    if (!autoDeleteDeviceRecordings || _pendingDeviceDeletes.isEmpty) return;
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteRetryAttempts = 0;
    _deviceDeleteDirty = false;
    await _flushPendingDeviceDeletes();
    if (!_heldForDeleteEvidence) return;
    await _awaitDeleteEvidenceInventory();
    if (_disposed || !connected || !_ble.isConnected) return;
    await _flushPendingDeviceDeletes();
  }

  /// Last bind/unbind we sent: true=bind, false=unbind, null=unknown.
  /// Feishu uses the same RX id (0x87) for both; we need this to interpret ACKs.
  bool? _pendingBindRequest;
  Timer? _postBindFileRefreshTimer;

  Future<void> bindDevice() async {
    if (recording || recordingPaused || deviceTakeMayBeOpen) {
      _setError(M.pairBlockedRecording);
      notifyListeners();
      return;
    }
    _pendingBindRequest = true;
    await _send(DeviceCommands.bind(), label: M.binding);
  }

  /// Unbind with the stock Feishu payload. This preserves recordings and
  /// disconnects BLE after a successful ACK.
  Future<void> unbindDevice() async {
    if (recording || recordingPaused || deviceTakeMayBeOpen) {
      _setError(M.pairBlockedRecording);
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
    await _send(DeviceCommands.unbind(), label: M.unbinding);
  }

  Future<void> resetDevice() async {
    if (_liveProcessing || _finalizingRecordings.isNotEmpty) {
      _setError(M.saveBeforeReset);
      notifyListeners();
      return;
    }
    // A dropped take or an in-flight automatic pull still owns the device and
    // the wire; the same busy protection used by device deletes applies.
    if (deviceTakeMayBeOpen) {
      _setError(M.blockedTakeUnknown);
      notifyListeners();
      return;
    }
    if (_autoTransferRunning) {
      _setError(M.autoTransferBusy);
      notifyListeners();
      return;
    }
    _clearDeviceActionState();
    final action = _recordPendingDeviceAction(_DeviceActionKind.reset);
    final sent = await _sendChecked(
      DeviceCommands.resetDevice(),
      label: M.factoryReset,
    );
    if (!sent && identical(_pendingDeviceAction, action)) {
      _pendingDeviceAction = null;
    }
  }

  Future<void> setFindMy(bool on) async {
    await _sendChecked(
      DeviceCommands.setFindMy(on),
      label: on ? M.enablingFindMy : M.disablingFindMy,
    );
  }

  // ── Wi‑Fi batch export ────────────────────────────────────────────────

  /// Snapshot of files to transfer, taken while still BLE-connected. Joining
  /// the device's SoftAP for the actual transfer causes a natural BLE drop,
  /// which wipes `files`/`selectedFileIds` — continueWifiExport() must not
  /// re-derive its target list from those afterwards or it sees nothing.
  List<OfflineFileEntry> _pendingExportTargets = [];

  /// Read-only test probe for the target list chosen at Wi-Fi export entry.
  @visibleForTesting
  List<OfflineFileEntry> get pendingWifiExportTargetsForTesting =>
      List.unmodifiable(_pendingExportTargets);

  bool _hasPendingWifiExport = false;
  bool _wifiHotspotAttention = false;
  WifiHotspotRecoveryNotice? _wifiHotspotRecoveryNotice;

  /// True when the hotspot session needs attention (still connected or the
  /// previous network could not be confirmed).
  bool get wifiHotspotNeedsAttention => _wifiHotspotAttention;

  /// User-visible notice that startup cleaned up an interrupted hotspot
  /// session; null when there is nothing to show.
  WifiHotspotRecoveryNotice? get wifiHotspotRecoveryNotice =>
      _wifiHotspotRecoveryNotice;

  /// True when attention came from a failed/unconfirmed restore after the
  /// leave step succeeded (the Mac is off the hotspot, but its previous
  /// network was not confirmed). False covers leave-unconfirmed cases.
  bool get wifiHotspotRestoreUnconfirmed {
    final leave = _wifi.lastLeaveOutcome;
    final restore = _wifi.lastRestoreOutcome;
    return leave == WifiLeaveResult.left &&
        (restore == WifiRestoreResult.failed ||
            restore == WifiRestoreResult.ssidUnknown);
  }

  /// Dismisses the startup recovery notice.
  void dismissWifiHotspotRecoveryNotice() {
    if (_wifiHotspotRecoveryNotice == null) return;
    _wifiHotspotRecoveryNotice = null;
    notifyListeners();
  }

  void _handleHotspotAttentionChanged(bool attention) {
    if (_disposed) return;
    if (_wifiHotspotAttention == attention) return;
    _wifiHotspotAttention = attention;
    if (attention) _wifiHotspotRecoveryNotice = null;
    notifyListeners();
  }

  /// Whether the current export mode uses automatic hotspot joining.
  bool get wifiAutoJoinHotspot => _wifi.autoJoinHotspot;

  Future<void> retryWifiAutoJoin() async {
    try {
      await _wifi.retryAutoJoin();
    } catch (e) {
      logAppError('Wi-Fi auto-join retry', e);
    }
  }

  /// Fast shutdown hook: disconnect from the device hotspot if still on it.
  Future<void> leaveDeviceHotspot() async {
    try {
      await _wifi.leaveForShutdown();
    } catch (e) {
      logAppError('Wi-Fi hotspot shutdown', e);
    }
  }

  /// Retries L + R from the attention state (startup recovery or a finished
  /// export whose network could not be confirmed).
  Future<void> retryWifiHotspotCleanup() async {
    if (_disposed) return;
    try {
      if (exportProgress.endpoint != null) {
        await _wifi.retryHotspotCleanup();
        if (!_disposed) {
          final leave = _wifi.lastLeaveOutcome;
          final restore = _wifi.lastRestoreOutcome;
          final done =
              leave == WifiLeaveResult.left &&
              (restore == WifiRestoreResult.restored ||
                  restore == WifiRestoreResult.left ||
                  restore == WifiRestoreResult.notOnDeviceHotspot ||
                  restore == WifiRestoreResult.noPreviousNetwork);
          if (done && _wifiHotspotAttention) {
            _wifiHotspotAttention = false;
            notifyListeners();
          }
        }
      } else {
        final result = await _wifi.retryStartupHotspotRecovery();
        if (result == WifiRestoreResult.restored ||
            result == WifiRestoreResult.left ||
            result == WifiRestoreResult.notOnDeviceHotspot ||
            result == WifiRestoreResult.noPreviousNetwork) {
          _wifiHotspotAttention = false;
          if (result == WifiRestoreResult.restored) {
            _wifiHotspotRecoveryNotice = WifiHotspotRecoveryNotice.restored;
          } else if (result == WifiRestoreResult.left) {
            _wifiHotspotRecoveryNotice = WifiHotspotRecoveryNotice.left;
          }
          notifyListeners();
        }
      }
    } catch (e) {
      logAppError('Wi-Fi hotspot cleanup retry', e);
    }
  }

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

  /// Completes when the newest pending-resume probe has published its result;
  /// a superseded probe awaits it before returning so callers of the refresh
  /// observe the newest outcome.
  Completer<void>? _pendingWifiRefreshDone;

  /// Invalidates late handshake compensations when another Wi-Fi outcome
  /// writer takes over the same run.
  int _wifiOutcomeEpoch = 0;

  @visibleForTesting
  Future<void> refreshPendingWifiExportForTesting() =>
      _refreshPendingWifiExport();

  int _wifiExportRun = 0;

  /// Open device SoftAP and wait for IP:port. UI should then prompt join.
  Future<WifiEndpoint?> beginWifiExport() async {
    if (_disposed) return null;
    if (_wifiPrepareToken != null ||
        _wifiContinuePendingRun != null ||
        _wifiContinueBusyRun != null ||
        _wifiResumeTransferRunning ||
        isWifiExportSession ||
        isExporting) {
      _setError(M.transferBusyRetry);
      notifyListeners();
      return null;
    }
    if (_liveProcessing) {
      _setError(M.saveBeforeExport);
      notifyListeners();
      return null;
    }
    if (deviceTakeMayBeOpen) {
      _setError(M.blockedTakeUnknown);
      notifyListeners();
      return null;
    }
    // Opening the SoftAP disconnects BLE: it must never start while the serial
    // batch or single-file pull owns the link.
    if (_bleBatchDownloadRunning) {
      _setError(M.batchDownloadInProgressExport);
      notifyListeners();
      return null;
    }
    if (downloadingFileId != null || _downloadAndTranscribeRunning) {
      _setError(M.blockedTransferBusy);
      notifyListeners();
      return null;
    }
    if (_wavCleanupRunning) {
      _setError(M.wavCleanupRunning);
      notifyListeners();
      return null;
    }
    if (deletingDeviceFileIds.isNotEmpty || _deviceDeleteConfirmationActive) {
      _setError(M.transferBusyRetry);
      notifyListeners();
      return null;
    }
    _resetWifiExportResult();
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
      _setError(M.connectBleFirst);
      notifyListeners();
      return null;
    }
    final initialSelection = selectedFileIds.toSet();
    final allAtEntry = initialSelection.isEmpty;
    final considered = allAtEntry
        ? List<OfflineFileEntry>.of(files)
        : <OfflineFileEntry>[
            for (final file in files)
              if (initialSelection.contains(file.fileId)) file,
          ];
    final prepareToken = ++_wifiPrepareSeq;
    _wifiPrepareToken = prepareToken;
    bool current() =>
        !_disposed &&
        run == _wifiExportRun &&
        _wifiPrepareToken == prepareToken;
    final verdicts = <int, bool>{};
    try {
      // Fresh re-verification pass 1: a cached display-positive answer never
      // removes a repair target. A selection of at most one yield window runs
      // without suspending, so the prepare window turns busy synchronously.
      final pass1 = _wifiFreshVerifyPass(
        List<OfflineFileEntry>.of(considered),
        verdicts,
        current,
      );
      if (pass1 != null) {
        await pass1;
        if (!current()) return null;
      }
      if (!current()) return null;
      var refusal = _wifiPrepareRefusalMessage();
      if (refusal != null) {
        _pendingExportTargets = [];
        _setError(refusal);
        phase = connected ? AppPhase.ready : AppPhase.idle;
        statusMessage = null;
        notifyListeners();
        return null;
      }
      final finalSelection = selectedFileIds.toSet();
      if (!allAtEntry && !setEquals(finalSelection, initialSelection)) {
        final secondPass = <OfflineFileEntry>[
          for (final file in List<OfflineFileEntry>.of(files))
            if (finalSelection.contains(file.fileId) &&
                !verdicts.containsKey(file.fileId))
              file,
        ];
        final pass2 = _wifiFreshVerifyPass(secondPass, verdicts, current);
        if (pass2 != null) {
          await pass2;
          if (!current()) return null;
        }
        if (!current()) return null;
        refusal = _wifiPrepareRefusalMessage();
        if (refusal != null) {
          _pendingExportTargets = [];
          _setError(refusal);
          phase = connected ? AppPhase.ready : AppPhase.idle;
          statusMessage = null;
          notifyListeners();
          return null;
        }
      }
      final finalFiles = List<OfflineFileEntry>.of(files);
      final universe = allAtEntry
          ? <int>{for (final file in considered) file.fileId}
          : finalSelection;
      if (!allAtEntry && finalSelection.isEmpty) {
        _pendingExportTargets = [];
        _setError(M.noFilesSelected);
        notifyListeners();
        return null;
      }
      final targets = <OfflineFileEntry>[
        for (final file in finalFiles)
          if (universe.contains(file.fileId) &&
              verdicts[file.fileId] != true &&
              !_isRecordingAudioLocked(
                file.fileId,
                localPathFor(file.fileId),
              ))
            file,
      ];
      if (targets.isEmpty) {
        _pendingExportTargets = [];
        _setError(allAtEntry ? M.allExported : M.selectedExported);
        notifyListeners();
        return null;
      }
      _pendingExportTargets = List.of(targets);

      errorMessage = null;
      phase = AppPhase.busy;
      _setStatus(M.preparingDownload);
      notifyListeners();

      if (_autoTransferRunning) {
        await _yieldAutoTransfer();
        if (!current()) return null;
      }
      final postRefusal = _wifiPrepareRefusalMessage();
      if (postRefusal != null) {
        _pendingExportTargets = [];
        _setError(postRefusal);
        phase = connected ? AppPhase.ready : AppPhase.idle;
        statusMessage = null;
        notifyListeners();
        return null;
      }

      // Ensure ECDH session before SoftAP so file keys can be unwrapped.
      if (!encryptReady) {
        final ok = await establishEncryptSession();
        if (!current()) return null;
        // The shared handshake publishes `ready` on success, timeout and
        // failure. This export still owns the preparation window until the
        // SoftAP is opened, so restore `busy` while the token is ours.
        phase = AppPhase.busy;
        if (!ok) {
          _setStatus(M.decryptFailedReconnect);
          notifyListeners();
        }
      }
      if (!current()) return null;

      _setStatus(M.openingDeviceWifi);
      notifyListeners();

      try {
        _wifi.autoJoinHotspot =
            (await AppSettingsStore.load()).wifiJoinMode == WifiJoinMode.auto;
      } catch (_) {
        _wifi.autoJoinHotspot = false;
      }
      if (!current()) return null;

      if (_liveProcessing ||
          recording ||
          recordingPaused ||
          deviceTakeMayBeOpen ||
          downloadingFileId != null ||
          _bleBatchDownloadRunning ||
          !_ble.isConnected) {
        _pendingExportTargets = [];
        _setError(
          (_liveProcessing || recording || recordingPaused)
              ? M.saveBeforeExport
              : deviceTakeMayBeOpen
              ? M.blockedTakeUnknown
              : !_ble.isConnected
              ? M.connectBleFirst
              : M.blockedTransferBusy,
        );
        phase = connected ? AppPhase.ready : AppPhase.idle;
        statusMessage = null;
        notifyListeners();
        return null;
      }

      try {
        _syncWifiDeviceId();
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
        _setStatus(M.connectDeviceWifi(ep.ssid));
        // Stay "busy" while awaiting join so other ops don't collide.
        notifyListeners();
        return ep;
      } catch (e) {
        if (!current()) return null;
        logAppError('Wi-Fi export start', e);
        final message = wifiExportErrorText(e);
        _setErrorText(message);
        // The join sheet reads exportProgress.error, not errorMessage.
        exportProgress = exportProgress.copyWith(
          phase: ExportPhase.error,
          error: message,
          clearAutoJoinStage: true,
          verifyingIntegrity: false,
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

  /// The refusal message the Wi-Fi prepare window must report right now, or
  /// null when it may continue (same conditions and precedence as the entry
  /// gates, including a link that dropped during the fresh pass).
  UserMessage? _wifiPrepareRefusalMessage() {
    final refuse =
        _liveProcessing ||
        recording ||
        recordingPaused ||
        deviceTakeMayBeOpen ||
        downloadingFileId != null ||
        _bleBatchDownloadRunning ||
        _downloadAndTranscribeRunning ||
        _wavCleanupRunning ||
        deletingDeviceFileIds.isNotEmpty ||
        _deviceDeleteConfirmationActive ||
        !connected ||
        !_ble.isConnected;
    if (!refuse) return null;
    return (_liveProcessing || recording || recordingPaused)
        ? M.saveBeforeExport
        : deviceTakeMayBeOpen
        ? M.blockedTakeUnknown
        : _wavCleanupRunning
        ? M.wavCleanupRunning
        : (!connected || !_ble.isConnected)
        ? M.connectBleFirst
        : M.blockedTransferBusy;
  }

  /// Fresh re-verification pass of the Wi-Fi prepare window over [passFiles].
  ///
  /// Each entry's candidates are read fresh from disk in order (recording
  /// every visited candidate's facts) and stop at the first exact copy; the
  /// facts feed the index back through precise adopt/remove and one batched
  /// directory refresh per turn (every 8 entries).
  ///
  /// Returns null when the pass completed synchronously (at most one yield
  /// window of entries): a small selection never suspends before the caller
  /// marks the prepare window busy. A larger pass processes the first window
  /// synchronously and returns the future that yields and finishes the rest.
  Future<void>? _wifiFreshVerifyPass(
    List<OfflineFileEntry> passFiles,
    Map<int, bool> verdicts,
    bool Function() current,
  ) {
    final touchedDirs = <String>{};
    void flushDirs() {
      if (touchedDirs.isEmpty) return;
      _localFactsPreciseRefreshDirs(touchedDirs);
      touchedDirs.clear();
    }

    for (var i = 0; i < passFiles.length; i++) {
      if (!current()) return null;
      _wifiFreshVerifyEntry(passFiles[i], verdicts, touchedDirs);
      if ((i + 1) % RecorderController._localFactsActionYieldEntries == 0 &&
          i + 1 < passFiles.length) {
        flushDirs();
        return _continueWifiFreshVerifyPass(
          passFiles,
          i + 1,
          verdicts,
          current,
          touchedDirs,
        );
      }
    }
    if (!current()) return null;
    flushDirs();
    return null;
  }

  Future<void> _continueWifiFreshVerifyPass(
    List<OfflineFileEntry> passFiles,
    int start,
    Map<int, bool> verdicts,
    bool Function() current,
    Set<String> touchedDirs,
  ) async {
    void flushDirs() {
      if (touchedDirs.isEmpty) return;
      _localFactsPreciseRefreshDirs(touchedDirs);
      touchedDirs.clear();
    }

    await Future<void>.delayed(Duration.zero);
    if (!current()) return;
    for (var i = start; i < passFiles.length; i++) {
      if (!current()) return;
      _wifiFreshVerifyEntry(passFiles[i], verdicts, touchedDirs);
      if ((i + 1) % RecorderController._localFactsActionYieldEntries == 0 &&
          i + 1 < passFiles.length) {
        flushDirs();
        await Future<void>.delayed(Duration.zero);
        if (!current()) return;
      }
    }
    if (!current()) return;
    flushDirs();
  }

  /// Freshly re-verifies one inventory entry and feeds the visited candidate
  /// facts back into the index.
  void _wifiFreshVerifyEntry(
    OfflineFileEntry file,
    Map<int, bool> verdicts,
    Set<String> touchedDirs,
  ) {
    final visited = <({String path, _LocalFileFacts? facts})>[];
    var exact = false;
    for (final path in _localCopyCandidates(file.fileId)) {
      final facts = _localFileFactsFor(path);
      visited.add((path: path, facts: facts));
      if (facts == null) continue;
      if (!_matchesExactLocalCopy(
        name: p.basename(_localFactsKey(path)),
        length: facts.length,
        wavDurationMs: facts.wavDurationMs,
        file: file,
      )) {
        continue;
      }
      if (_exportOwnedByCurrentDevice(path, facts)) {
        exact = true;
        break;
      }
    }
    verdicts[file.fileId] = exact;
    for (final item in visited) {
      if (item.facts != null) {
        _localFactsPreciseAdopt(
          item.path,
          item.facts!,
          refreshDirStamp: false,
        );
      } else {
        _localFactsPreciseRemove(item.path);
      }
      touchedDirs.add(_localFactsPathOf(item.path).dir);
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
        _downloadAndTranscribeRunning ||
        _wavCleanupRunning ||
        deletingDeviceFileIds.isNotEmpty ||
        _deviceDeleteConfirmationActive ||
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

  /// Drops the persisted resume plan without touching any local export file.
  Future<void> discardPendingWifiExport() async {
    if (_disposed || isWifiExportSession || isExporting) return;

    final entryRun = _wifiExportRun;
    final entryPrepare = _wifiPrepareToken;
    final hadContinue = _wifiContinuePendingRun == entryRun;
    final handshake = hadContinue ? _wifiContinueHandshake : null;
    final priorError = _captureError();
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

    _StatusSnapshot? outcomeStatus = _captureStatus();
    if (ownsPreparingBusy) {
      final before = phase;
      _releaseBusyIfIdle();
      if (phase != before) {
        _setStatus(null);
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
      final msg = M.deviceWifiNotReady.text(AppL10n.current);
      _setError(M.deviceWifiNotReady);
      // The join sheet only reads exportProgress.error, not errorMessage —
      // without this it silently resets with no visible feedback.
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
        clearAutoJoinStage: true,
        verifyingIntegrity: false,
      );
      notifyListeners();
      return const [];
    }
    final targets = _pendingExportTargets;
    if (targets.isEmpty) {
      final msg = M.noFilesSelected.text(AppL10n.current);
      _setError(M.noFilesSelected);
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
        clearAutoJoinStage: true,
        verifyingIntegrity: false,
      );
      notifyListeners();
      return const [];
    }
    _resetWifiExportResult();

    phase = AppPhase.busy;
    _setStatus(
      encryptReady ? M.wifiTransferDecrypting : M.wifiTransferring,
    );
    notifyListeners();

    try {
      _syncWifiDeviceId();
      final boundDevice = (id: _wifi.deviceId);
      final hookToken = ++_wifiVerifyToken;
      Future<void> beforeTeardown(List<String> committedPaths) async {
        try {
          if (_disposed ||
              run != _wifiExportRun ||
              _wifiVerification?.run == run) {
            return;
          }
          await _verifyAndPublishWifiTransfer(
            run: run,
            token: hookToken,
            targets: targets,
            rawPaths: committedPaths,
            device: boundDevice,
          );
        } catch (e) {
          logAppError('Wi-Fi export verification', e);
          if (run == _wifiExportRun && hookToken == _wifiVerifyToken) {
            _wifiVerification = null;
          }
        }
      }

      final rawPaths = await _wifi.transferFiles(
        endpoint: ep,
        files: targets,
        beforeTeardown: beforeTeardown,
      );
      if (run != _wifiExportRun) return const [];
      final paths = await _applyWifiTransferResult(
        run: run,
        targets: targets,
        rawPaths: rawPaths,
        device: boundDevice,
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
      _resetWifiExportResult(verified: true);
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: M.exportFailed.text(AppL10n.current),
        savedPaths: const [],
        error: message,
        clearAutoJoinStage: true,
        verifyingIntegrity: false,
      );
      _setErrorText(message);
      phase = connected ? AppPhase.ready : AppPhase.idle;
      _setStatus(M.exportFailed);
      notifyListeners();
      _reconnectBleAfterWifiExport();
      unawaited(_refreshPendingWifiExport());
      return const [];
    }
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
    try {
      for (final file in files) {
        if (file.fileId != fileId) continue;
        return _readLocalCopyExact(file);
      }
      return false;
    } finally {
      _finishLocalFactsRead();
      _maybeRequestLocalFactsReconcile(legacy: true);
    }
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

  /// Load local [path] and start playback. Tapping the same track pauses.
  ///
  /// Completed exports are standard WAV. Legacy raw Opus files are still muxed
  /// to Ogg on demand for playback compatibility.
  Future<void> playExported(String path, {int? fileId}) async {
    if (_isRecordingAudioLocked(fileId ?? fileIdFromPath(path), path)) {
      _setError(M.savedBeforePlay);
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
        _setError(M.recordingNotFoundRedownload);
        _setStatus(M.cannotPlay);
        notifyListeners();
        return;
      }
      final length = await file.length();
      if (_disposed || gen != _playbackGeneration) return;
      if (length == 0) {
        final cleared = await _clearStalePlayback();
        if (_disposed || cleared != _playbackGeneration) return;
        _setError(M.fileEmptyCannotPlay);
        _setStatus(M.cannotPlay);
        notifyListeners();
        return;
      }
      // `.opus.bin` is still device ciphertext. Reject it before the shared
      // catch below can replace the reason with the generic "重新下载" copy;
      // the row stays available for explicit delete/diagnosis only.
      if (ExportCatalog.isEncryptedRawPath(path)) {
        _setError(M.notDecryptedCannotPlay);
        _setStatus(M.cannotPlay);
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
      _setStatus(M.preparingPlaybackNamed(path.split('/').last));
      notifyListeners();

      final playPath = await OggOpus.ensurePlayable(path);
      if (_disposed || gen != _playbackGeneration) return;
      final len = await File(playPath).length();
      if (_disposed || gen != _playbackGeneration) return;
      if (len < 64) {
        throw StateError(AppL10n.current.errorInvalidPlayableAudio(len));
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
      if (duration > Duration.zero) {
        _setStatus(M.playingAt(sec.toStringAsFixed(1)));
      } else {
        _setStatus(M.playingNamed(path.split('/').last));
      }
      notifyListeners();
    } catch (e) {
      // A superseded request must not overwrite the newer request's state.
      if (_disposed || gen != _playbackGeneration) return;
      _setError(M.playbackFailedRedownload);
      _setStatus(M.cannotPlay);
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
      _setError(M.seekFailed);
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
      _setError(M.playbackSpeedFailed);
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
    final priorError = _captureError();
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
        status: _statusSnapshotFor(M.exportCancelled),
        error: priorError,
      );
    }
    final outcomeEpoch = _wifiOutcomeEpoch;
    // The cancelled run may not fire its stale progress tail afterwards.
    _resetWifiProgressThrottle();
    _resetWifiExportResult();
    await _wifi.cancel();
    if (_disposed || run != _wifiExportRun || outcomeEpoch != _wifiOutcomeEpoch) {
      return;
    }
    _wifiResumePlan = null;
    _pendingExportTargets = [];
    phase = connected ? AppPhase.ready : AppPhase.idle;
    _setStatus(M.exportCancelled);
    notifyListeners();
    _reconnectBleAfterWifiExport();
    unawaited(_refreshPendingWifiExport());
  }

  /// Rescans for BLE after a Wi-Fi handoff without overwriting the export
  /// outcome copy/phase the caller just published.
  bool _preserveOutcomeOnScan = false;

  Future<void> copyWifiCredentials() async {
    final s = exportProgress.ssid;
    final pw = exportProgress.password;
    if (s == null || pw == null) return;
    await Clipboard.setData(
      ClipboardData(
        text: AppL10n.current.statusWifiCredentialsClipboard(s, pw),
      ),
    );
    _setStatus(M.credentialsCopied);
    notifyListeners();
  }

  void clearExportState() {
    // Clearing is a run boundary: a pending progress tail must not publish the
    // state that was just cleared.
    _resetWifiProgressThrottle();
    exportProgress = ExportProgress();
    _resetWifiExportResult();
    notifyListeners();
  }

  /// Battery percentage at or below which the low-battery alert fires once
  /// per downward crossing.
  static const int lowBatteryPercent = 20;
  bool _lowBatteryLatched = false;
  String? _lowBatteryLatchDeviceId;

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
    _batchTranscriptionCancelRequested = true;
    _batchProgress = null;
    _pendingTranscriptionApproval = null;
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
    _batchTask = null;
    _batchTaskOwner = null;
    _batchTaskProgressNotifyTail?.cancel();
    _batchTaskProgressNotifyTail = null;
    _lastBatchTaskProgressNotifyAt = null;
    _clearDeviceStorageRefreshing();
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
    // Abandon any scheduled or in-flight local-facts reconciliation so its
    // late resumptions drop without publishing, adopting or notifying.
    _localFactsReconcileEpoch++;
    _localFactsReconcileRunId++;
    _localFactsReconcileScheduled = false;
    _localFactsReconcileRunning = false;
    _localFactsReconcileQueued = false;
    final localFactsDone = _localFactsReconcileDone;
    _localFactsReconcileDone = null;
    if (localFactsDone != null && !localFactsDone.isCompleted) {
      localFactsDone.complete();
    }
    final localFactsQueuedDone = _localFactsReconcileQueuedDone;
    _localFactsReconcileQueuedDone = null;
    if (localFactsQueuedDone != null && !localFactsQueuedDone.isCompleted) {
      localFactsQueuedDone.complete();
    }
    _wifiResumeTransferRunning = false;
    _wifiResumeTransferRun = null;
    _wifiContinuePendingRun = null;
    _wifiContinueBusyRun = null;
    _wifiContinueHandshake = null;
    _wifiPrepareToken = null;
    _wifiExportRun++;
    _wifiVerification = null;
    _wifiVerifyToken++;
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
    // An owned index is closed (flush + detach from the process drain set);
    // an injected one belongs to the caller, so it is only flushed.
    if (_ownsExportProvenance) {
      unawaited(_exportProvenance.close());
    } else {
      unawaited(_exportProvenance.flush());
    }
    _wifi.dispose();
    // Stops the 5 s default-input poll; a live timer would keep the process
    // (and widget tests) alive after the controller is gone.
    _audioInputService.dispose();
    _ble.dispose();
    super.dispose();
  }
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
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
  }) async {
    try {
      return await WifiNetworkService.instance.prepareSession(
        targetSsid: targetSsid,
        deviceIp: deviceIp,
      );
    } catch (error) {
      debugPrint('[Wifi] prepare adapter failed: ${error.runtimeType}');
      return const WifiPrepareResult.unknown();
    }
  }

  @override
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
  }) async {
    try {
      final source = _joinHiddenSource;
      final result = source == null
          ? await WifiNetworkService.instance.joinHidden(
              ssid: ssid,
              password: password,
              confirmOnHotspot: confirmOnHotspot,
            )
          : await source(ssid: ssid, password: password);
      switch (result) {
        case WifiJoinResult.joined:
          return WifiAutoJoinStatus.joined;
        case WifiJoinResult.notCapable:
          return WifiAutoJoinStatus.notCapable;
        case WifiJoinResult.wifiOff:
          return WifiAutoJoinStatus.wifiOff;
        case WifiJoinResult.permissionDenied:
          return WifiAutoJoinStatus.permissionDenied;
        case WifiJoinResult.adminRequired:
          return WifiAutoJoinStatus.adminRequired;
        case WifiJoinResult.notFound:
          return WifiAutoJoinStatus.notFound;
        case WifiJoinResult.failed:
          return WifiAutoJoinStatus.failed;
      }
    } catch (error) {
      debugPrint('[Wifi] join adapter failed: ${error.runtimeType}');
      return WifiAutoJoinStatus.failed;
    }
  }

  @override
  Future<WifiLeaveResult> leave({
    Future<bool> Function()? isOnHotspot,
  }) async {
    try {
      return await WifiNetworkService.instance.leave(
        isOnHotspot: isOnHotspot,
      );
    } catch (error) {
      debugPrint('[Wifi] leave adapter failed: ${error.runtimeType}');
      return WifiLeaveResult.failed;
    }
  }

  @override
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  }) async {
    try {
      final source = _restorePreviousSource;
      final result = source == null
          ? await WifiNetworkService.instance.restorePrevious(
              isOnHotspot: isOnHotspot,
            )
          : await source();
      if (result != WifiRestoreResult.restored &&
          result != WifiRestoreResult.noPreviousNetwork &&
          result != WifiRestoreResult.left) {
        debugPrint('[Wifi] restore result: ${result.name}');
      }
      return result;
    } catch (error) {
      debugPrint('[Wifi] restore adapter failed: ${error.runtimeType}');
      return WifiRestoreResult.failed;
    }
  }

  @override
  Future<void> clearSession() async {
    try {
      await WifiNetworkService.instance.clearHotspotSession();
    } catch (error) {
      debugPrint('[Wifi] clear session adapter failed: ${error.runtimeType}');
    }
  }

  @override
  Future<void> leaveForShutdown() async {
    try {
      await WifiNetworkService.instance.disassociateForShutdown();
    } catch (error) {
      debugPrint('[Wifi] shutdown adapter failed: ${error.runtimeType}');
    }
  }

  @override
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  }) async {
    try {
      return await WifiNetworkService.instance.recoverInterruptedSession(
        isOnHotspot: isOnHotspot,
      );
    } catch (error) {
      debugPrint('[Wifi] recovery adapter failed: ${error.runtimeType}');
      return const WifiRecoveryResult(WifiRecoveryOutcome.attention);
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
