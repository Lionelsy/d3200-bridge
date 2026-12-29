// Public named parameters stay readable while the fields stay private, so
// initializing formals (`this._field`) cannot be used for this constructor.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../audio/pcm_tap.dart';
import '../l10n/app_l10n.dart';
import '../state/recording.dart';
import '../state/asr_profile_store.dart';
import '../state/asr_profile_transaction.dart';
import '../state/asr_secret_save_journal.dart';
import '../state/asr_settings_store.dart';
import '../state/hotword_store.dart';
import 'app_paths.dart';
import 'asr_config.dart';
import 'asr_destination.dart';
import 'asr_packaging.dart';
import 'asr_pcm_source.dart';
import 'asr_profile.dart';
import 'asr_profile_match.dart';
import 'asr_provider_adapter.dart';
import 'asr_provider_registry.dart';
import 'asr_service/adapters/doubao_adapter.dart';
import 'asr_service/adapters/inference_adapter.dart';
import 'asr_service/adapters/openai_adapter.dart';
import 'asr_service/adapters/xfyun_iat_adapter.dart';
import 'asr_service/adapters/xfyun_lfasr_adapter.dart';
import 'asr_service/local_stream_segmenter.dart';
import 'asr_secret_bundle.dart';
import 'asr_secret_bundle_store.dart';
import 'asr_secret_store.dart';
import 'asr_transport.dart';
import 'transcription_engine_service.dart';
import 'transcription_model_catalog.dart';
import 'transcription_model_store.dart';
import 'transcription_presets.dart';

export 'asr_pcm_source.dart' show AsrLocalPcmCallbacks;

part 'asr_service/models.dart';
part 'asr_service/take_session.dart';
part 'asr_service/settings_credentials.dart';
part 'asr_service/transport_session.dart';
part 'asr_service/events_health.dart';
part 'asr_service/profile_runtime.dart';
part 'asr_service/destination.dart';
part 'asr_service/profile_take_session.dart';
part 'asr_service/profile_local_transcription.dart';
part 'asr_service/profile_local_engine.dart';
part 'asr_service/inference_reply.dart';

/// Profile-backed whole-file transcription primitive.
///
/// The service builds this closure from the active profile, adapter and secret
/// bundle so the controller can stream one decoded recording through the
/// adapter without exposing adapter internals to UI/state code.
typedef AsrLocalPcmRunner = Future<String> Function(
  Uint8List pcm16k,
  AsrLocalPcmCallbacks callbacks,
);

/// A one-shot upload handle for a saved local file.
///
/// Built by [AsrService.openLocalTranscription] from the already-loaded
/// settings plus the resolved key. It owns no take, no session and no socket;
/// [upload] is the one upload primitive for this path.
@immutable
class AsrLocalClient {
  const AsrLocalClient._({
    required AsrEndpoint? endpoint,
    required this.bearer,
    required this.settings,
    required AsrHttpClient http,
    AsrLocalPcmRunner? profileRunner,
    BoundedPcmRun? boundedRunner,
    List<String> secretValues = const <String>[],
    TranscriptionDestination? destination,
  }) : _endpoint = endpoint,
       _http = http,
       _profileRunner = profileRunner,
       _boundedRunner = boundedRunner,
       _destination = destination,
       secretValues = secretValues;

  final AsrEndpoint? _endpoint;

  /// Legacy HTTP endpoint. Profile-backed whole-file clients use
  /// [transcribePcm16k]; a plain inference profile's text-only [upload] still
  /// reads this getter.
  AsrEndpoint get endpoint =>
      _endpoint ?? (throw StateError('profile client has no HTTP endpoint'));
  final String? bearer;
  final AsrSettings settings;
  final AsrHttpClient _http;
  final AsrLocalPcmRunner? _profileRunner;
  final BoundedPcmRun? _boundedRunner;
  final TranscriptionDestination? _destination;

  /// Destination identity captured when this client was opened.
  ///
  /// Non-null on every ready client; the chunks of one file keep going to
  /// this destination even if the configuration changes meanwhile.
  TranscriptionDestination? get destination => _destination;

  /// Every non-empty credential value belonging to this client, for redaction.
  final List<String> secretValues;

  /// Whether this handle transcribes whole 16 kHz PCM via a provider adapter.
  bool get supportsWholeFilePcm => _profileRunner != null;

  /// Whether this handle transcribes a local file through the bounded PCM
  /// source without buffering the whole decoded audio.
  bool get supportsBoundedPcm => _boundedRunner != null;

  /// Uploads one 16 kHz PCM16 mono WAV and returns the recognized text.
  ///
  /// [abort] cancels the request in flight: the connection is closed and the
  /// call fails with [AsrRequestCancelledException].
  Future<String> upload(List<int> wavBytes, {AsrRequestAbort? abort}) {
    final profileRunner = _profileRunner;
    if (profileRunner != null) {
      final pcm = xfyunExtractWavPcm16k(Uint8List.fromList(wavBytes));
      final callbackAbort = abort ?? AsrRequestAbort();
      return profileRunner(
        pcm,
        AsrLocalPcmCallbacks(
          onProgress: (_) {},
          isCancelled: () => callbackAbort.isAborted,
          verifyUnchanged: () async {},
          onNotice: (_) {},
        ),
      ).then<String>((text) {
        if (callbackAbort.isAborted) {
          throw const AsrRequestCancelledException();
        }
        return text;
      });
    }
    final endpoint = this.endpoint;
    if (settings.protocol == AsrApiProtocol.inference) {
      return _http.transcribeInferenceWav(
        endpoint.inferenceUri,
        wavBytes: wavBytes,
        bearer: bearer,
        language: settings.language,
        timeout: settings.timeout,
        abort: abort,
      );
    }
    return _http.transcribeWav(
      endpoint.transcriptionsUri,
      wavBytes: wavBytes,
      bearer: bearer,
      model: settings.model,
      language: settings.language,
      timeout: settings.timeout,
      abort: abort,
    );
  }

  /// Streams one whole 16 kHz PCM16 buffer through an adapter-backed profile.
  Future<String> transcribePcm16k(
    Uint8List pcm16k,
    AsrLocalPcmCallbacks callbacks,
  ) {
    final runner = _profileRunner;
    if (runner == null) {
      throw StateError('local transcription client is not profile-backed');
    }
    return runner(pcm16k, callbacks);
  }

  /// Transcribes one local file through the bounded PCM source.
  Future<String> transcribeBounded(
    LocalPcm16File file,
    AsrLocalPcmCallbacks callbacks,
  ) {
    final runner = _boundedRunner;
    if (runner == null) {
      throw StateError('local transcription client has no bounded runner');
    }
    return runner(file, callbacks);
  }
}

/// Semantic kind of the extra preparation caveat appended to ASR health copy.
///
/// Stored instead of the rendered text so a later locale switch renders the
/// caveat in the same language as the base line it is joined to.
enum _TransportNoteKind {
  batch,
  streamProbeSkipped,
  streamDowngradedHttp,
  streamDowngradedTimeout,
  streamDowngradedCannotConnect,
  streamDowngradedHandshakeFailed,
  streamDowngradedInvalidKey,
  streamDowngradedRaw,
}

typedef _TransportNote = ({
  _TransportNoteKind kind,
  int statusCode,
  String detail,
});

const _TransportNote _batchTransportNote = (
  kind: _TransportNoteKind.batch,
  statusCode: 0,
  detail: '',
);

/// A pure client for a user-configured ASR service (OpenAI-compatible or
/// native `/inference`).
///
/// This service never spawns a child process or looks for a local runtime
/// tree: it connects to the configured endpoint over HTTP/WebSocket, forwards
/// the decoded 48 kHz PCM16 mono stream that [PcmTap] already broadcasts on
/// 127.0.0.1:17890, and maps server messages back onto [AsrEvent]. When the
/// optional built-in local engine profile is active, its loopback endpoint and
/// per-spawn token are resolved through injected engine supervisor and model
/// store dependencies; spawning happens only inside that supervisor.
///
/// A second, explicitly user-triggered path uploads already-saved local files
/// through [openLocalTranscription] / [AsrLocalClient.upload]. That path is a
/// one-shot handle: it creates no take, owns no session, and never touches
/// health, events or the PcmTap socket.
///
/// Failure is always fail-closed: every network/transport error is contained
/// here and never blocks the recording state machine, BLE link or Typeless
/// path.
class AsrService {
  AsrService._({
    required AsrSettingsLoader settingsLoader,
    required AsrSettingsSaver settingsSaver,
    required AsrSecretStore? secretStore,
    required AsrHttpClient? httpClient,
    required int pcmPort,
    required Duration tailDrain,
    required Duration finalTimeout,
    required int maxBatchPendingChunks,
    required Duration connectTimeout,
    required Duration keychainProbeTimeout,
    required AsrStreamProbe streamProbe,
    required Duration wsProbeTimeout,
    required AsrSecretSaveJournal saveJournal,
    required AsrRetryPolicy retryPolicy,
    required int maxStreamBufferBytes,
    MethodChannel? keychainChannel,
    FileAsrSecretStore? fileStore,
    AsrProfileStore? profileStore,
    AsrProfileTransaction? profileTransaction,
    AsrSecretBundleStore? profileSecretStore,
    required void Function(String message)? logSink,
    TranscriptionEngineService? transcriptionEngineService,
    TranscriptionModelStore? transcriptionModelStore,
    Duration localEngineReadyTimeout = defaultLocalEngineReadyTimeout,
    Duration localEngineStopWaitTimeout = defaultLocalEngineStopWaitTimeout,
    int localEngineWholeFileMaxBytes = defaultLocalEngineWholeFileMaxBytes,
    bool bindLocalEngineHooks = false,
  }) : assert(maxBatchPendingChunks > 0),
       assert(maxStreamBufferBytes > 0),
       _settingsLoader = settingsLoader,
       _settingsSaver = settingsSaver,
       _secretStoreOverride = secretStore,
       _httpClient = httpClient ?? AsrHttpClient(),
       _ownsHttpClient = httpClient == null,
       _pcmPort = pcmPort,
       _tailDrain = tailDrain,
       _finalTimeout = finalTimeout,
       _maxBatchPendingChunks = maxBatchPendingChunks,
       _connectTimeout = connectTimeout,
       _keychainProbeTimeout = keychainProbeTimeout,
       _streamProbe = streamProbe,
       _wsProbeTimeout = wsProbeTimeout,
       _saveJournal = saveJournal,
       _retryPolicy = retryPolicy,
       _maxStreamBufferBytes = maxStreamBufferBytes,
       _keychainChannel = keychainChannel,
       _fileStore = fileStore,
       _profileStore = profileStore,
       _profileTransaction = profileTransaction,
       _profileSecretStoreOverride = profileSecretStore,
       _logSink = logSink,
       _transcriptionEngineServiceOverride = transcriptionEngineService,
       _transcriptionModelStoreOverride = transcriptionModelStore,
       _localEngineReadyTimeout = localEngineReadyTimeout,
       _localEngineStopWaitTimeout = localEngineStopWaitTimeout,
       _localEngineWholeFileMaxBytes = localEngineWholeFileMaxBytes,
       _bindLocalEngineHooks = bindLocalEngineHooks {
    if (_bindLocalEngineHooks) {
      _bindLocalEngineHealthHooks();
      _scheduleInitialLocalModelRefresh();
    }
  }

  void _scheduleInitialLocalModelRefresh() {
    unawaited(() async {
      try {
        await _localModelStore.refresh();
      } catch (_) {
        // Startup disk scanning is best effort and must never block ASR init.
      }
    }());
  }

  /// Upper bound on batch chunks that are queued but not uploading yet.
  ///
  /// One more chunk may be in flight (it already started uploading and cannot
  /// be withdrawn). At the default chunk window
  /// ([AsrSettings.defaultChunkSeconds] = 6 s) the 8 queued chunks hold ~48 s
  /// of 48 kHz PCM16 mono (~4.4 MiB), so a slow service during a long
  /// recording cannot grow the queue without limit. When the bound is reached
  /// the oldest queued chunk is dropped and logged, keeping the newest audio
  /// (including the stop-time tail) in place.
  static const int defaultMaxBatchPendingChunks = 8;

  /// Cold-start ceiling for waiting on the local transcription engine's
  /// `ready` marker. The supervisor enforces the same 60 s upper bound.
  static const Duration defaultLocalEngineReadyTimeout = Duration(seconds: 60);

  /// Bounded wait for the local transcription engine to become ready after a
  /// live take was stopped during its cold start. Covers a normal cold start
  /// after the stop while staying far below the 60 s engine-ready timeout and
  /// bounding how long the detail page waits for the final.
  static const Duration defaultLocalEngineStopWaitTimeout = Duration(
    seconds: 10,
  );

  /// Local file transcription uploads the whole WAV (and lets the helper's
  /// VAD split long audio) up to this size; larger recordings are chunked at
  /// >= 30 s so each request stays within the helper's 256 MiB body limit.
  static const int defaultLocalEngineWholeFileMaxBytes = 256 * 1024 * 1024;

  /// Production singleton over the real settings file and Keychain channel.
  static final AsrService instance = AsrService._(
    settingsLoader: AsrSettingsStore.loadSettings,
    settingsSaver: AsrSettingsStore.saveSettings,
    secretStore: null,
    httpClient: null,
    pcmPort: 17890,
    tailDrain: const Duration(milliseconds: 300),
    // Refine/tail inference can take longer than a request round-trip on a
    // cold model; the wait is async and never blocks recording or shutdown.
    finalTimeout: const Duration(seconds: 15),
    maxBatchPendingChunks: defaultMaxBatchPendingChunks,
    connectTimeout: const Duration(seconds: 2),
    keychainProbeTimeout: const Duration(seconds: 3),
    // 5 s budget for the WebSocket probe. Each connect stage is capped; the
    // probe never sends `{type:start}` and closes immediately.
    streamProbe: probeAsrWebSocket,
    wsProbeTimeout: const Duration(seconds: 5),
    saveJournal: const AsrSecretSaveJournal(),
    retryPolicy: const AsrRetryPolicy(),
    maxStreamBufferBytes: defaultMaxStreamBufferBytes,
    profileStore: AsrProfileStore(),
    profileTransaction: null,
    profileSecretStore: null,
    logSink: null,
    bindLocalEngineHooks: true,
  );

  /// Test seam: no process, no real settings file, no Keychain. Fake
  /// subclasses call `super.forTesting()`; unit tests can inject HTTP/WS
  /// endpoints by pointing [AsrSettings.baseUrl] at a local fake server.
  ///
  /// The WebSocket probe defaults to a no-op so transport-level tests keep
  /// their exact session counts; tests that exercise A6 must pass
  /// [probeAsrWebSocket] explicitly. [secretStore] keeps its meaning as an
  /// explicit store override (it wins over the ref-routed backend); when
  /// omitted, reads/writes follow `apiKeyRef`. [maxBatchPendingChunks] bounds
  /// the batch pending-upload queue (see [defaultMaxBatchPendingChunks]).
  @visibleForTesting
  AsrService.forTesting({
    AsrSettingsLoader? settingsLoader,
    AsrSettingsSaver? settingsSaver,
    AsrSecretStore? secretStore,
    AsrHttpClient? httpClient,
    int pcmPort = 17890,
    Duration tailDrain = Duration.zero,
    Duration finalTimeout = const Duration(seconds: 5),
    int maxBatchPendingChunks = defaultMaxBatchPendingChunks,
    Duration connectTimeout = const Duration(seconds: 2),
    Duration keychainProbeTimeout = const Duration(seconds: 3),
    AsrStreamProbe? streamProbe,
    Duration wsProbeTimeout = const Duration(seconds: 5),
    AsrSecretSaveJournal? saveJournal,
    AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
    int maxStreamBufferBytes = defaultMaxStreamBufferBytes,
    MethodChannel? keychainChannel,
    FileAsrSecretStore? fileStore,
    AsrProfileStore? profileStore,
    AsrProfileTransaction? profileTransaction,
    AsrSecretBundleStore? profileSecretStore,
    void Function(String message)? logSink,
    TranscriptionEngineService? transcriptionEngineService,
    TranscriptionModelStore? transcriptionModelStore,
    Duration localEngineReadyTimeout = defaultLocalEngineReadyTimeout,
    Duration localEngineStopWaitTimeout = defaultLocalEngineStopWaitTimeout,
    int localEngineWholeFileMaxBytes = defaultLocalEngineWholeFileMaxBytes,
  }) : this._(
         settingsLoader: settingsLoader ?? _defaultTestSettingsLoader,
         settingsSaver: settingsSaver ?? _noopSettingsSaver,
         secretStore: secretStore,
         httpClient: httpClient,
         pcmPort: pcmPort,
         tailDrain: tailDrain,
         finalTimeout: finalTimeout,
         maxBatchPendingChunks: maxBatchPendingChunks,
         connectTimeout: connectTimeout,
         keychainProbeTimeout: keychainProbeTimeout,
         streamProbe: streamProbe ?? _noopStreamProbe,
         wsProbeTimeout: wsProbeTimeout,
         saveJournal: saveJournal ?? const AsrSecretSaveJournal(),
         retryPolicy: retryPolicy,
         maxStreamBufferBytes: maxStreamBufferBytes,
         keychainChannel: keychainChannel,
         fileStore: fileStore,
         profileStore: profileStore,
         profileTransaction: profileTransaction,
         profileSecretStore: profileSecretStore,
         logSink: logSink ?? _noopLog,
         transcriptionEngineService: transcriptionEngineService,
         transcriptionModelStore: transcriptionModelStore,
         localEngineReadyTimeout: localEngineReadyTimeout,
         localEngineStopWaitTimeout: localEngineStopWaitTimeout,
         localEngineWholeFileMaxBytes: localEngineWholeFileMaxBytes,
         bindLocalEngineHooks:
             transcriptionEngineService != null ||
             transcriptionModelStore != null,
       );

  static const int defaultMaxStreamBufferBytes = 1024 * 1024;

  /// Pre-roll audio buffered while a cold local engine starts (or while a
  /// paused local-engine take keeps the helper ready). The supervisor's ready
  /// budget is 60 s, so 2 MiB covers 65.5 s of 16 kHz mono PCM16 instead of
  /// silently dropping the start of the recording at ~32.8 s.
  static const int localEnginePreludeBufferBytes = 2 * 1024 * 1024;

  static Future<AsrSettings> _defaultTestSettingsLoader() async =>
      const AsrSettings();

  static Future<void> _noopSettingsSaver(AsrSettings settings) async {}

  static Future<void> _noopStreamProbe(
    Uri uri, {
    String? bearer,
    required Duration timeout,
  }) async {}

  static void _noopLog(String message) {}

  final AsrSettingsLoader _settingsLoader;
  final AsrSettingsSaver _settingsSaver;
  final AsrSecretStore? _secretStoreOverride;
  final AsrHttpClient _httpClient;
  final bool _ownsHttpClient;
  final int _pcmPort;
  final Duration _tailDrain;
  final Duration _finalTimeout;
  final int _maxBatchPendingChunks;
  final Duration _connectTimeout;
  final Duration _keychainProbeTimeout;
  final AsrStreamProbe _streamProbe;
  final Duration _wsProbeTimeout;
  final AsrRetryPolicy _retryPolicy;
  final int _maxStreamBufferBytes;
  final MethodChannel? _keychainChannel;
  final FileAsrSecretStore? _fileStore;
  final AsrProfileStore? _profileStore;
  final AsrProfileTransaction? _profileTransaction;
  final AsrSecretBundleStore? _profileSecretStoreOverride;
  final MemoryAsrSecretStore _memoryStore = MemoryAsrSecretStore();
  final void Function(String message)? _logSink;
  final TranscriptionEngineService? _transcriptionEngineServiceOverride;
  final TranscriptionModelStore? _transcriptionModelStoreOverride;
  final Duration _localEngineReadyTimeout;
  final Duration _localEngineStopWaitTimeout;
  final int _localEngineWholeFileMaxBytes;
  final bool _bindLocalEngineHooks;

  final ValueNotifier<AsrServiceHealth> _health =
      ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);

  /// Human-readable detail for the current health (unconfigured reason,
  /// reconnect progress, auth failure, …). Shown on the settings page only.
  final ValueNotifier<String?> _healthDetail = ValueNotifier<String?>(null);

  /// Event stream from the service. The controller filters by take token and
  /// by take identity itself.
  final StreamController<AsrEvent> _events =
      StreamController<AsrEvent>.broadcast();

  ValueListenable<AsrServiceHealth> get health => _health;
  ValueListenable<String?> get healthDetail => _healthDetail;
  Stream<AsrEvent> get events => _events.stream;

  /// Whether the live ASR client has been started (or armed on demand).
  bool get isStarted => _started;

  /// Clears a sticky `failed` / `unavailable` health state back to `stopped`
  /// when a user-initiated test succeeds for the currently active [profileId].
  void clearFailedHealthForProfile(String profileId) =>
      _clearFailedHealthForProfile(profileId);

  /// Restores a failed/unavailable probe health snapshot if a subsequent stop
  /// cleared it back to `stopped`.
  void restoreProbeFailure(AsrServiceHealth health, String? detail) =>
      _restoreProbeFailure(health, detail);

  /// Verifies locally (without spawning the local transcription helper) that the active local
  /// engine profile's selected catalog model is downloaded and ready on disk.
  Future<AsrAvailability> checkLocalEngineModelReady({
    bool publishUnavailable = false,
  }) => _checkLocalEngineModelReady(publishUnavailable: publishUnavailable);

  AsrSettings _settings = const AsrSettings();
  bool _settingsLoaded = false;
  AsrEndpoint? _endpoint;
  AsrSecretStore? _secretStore;
  String? _secretStoreRef;
  String? _apiKey;
  bool _apiKeyLoaded = false;
  String? _apiKeyError;

  final AsrSecretSaveJournal _saveJournal;

  /// Last journal record read or written in this process.
  ///
  /// It keeps the operation and target backend even after `loadSettings` has
  /// replaced `_settings` with a file whose `apiKeyRef` was already cleared, so
  /// a retried clear still deletes the backend the failed clear targeted.
  AsrSecretSaveRecord? _saveJournalRecord;

  /// A save's settings file was written but its key write/clear could not be
  /// confirmed (or its journal marker could not be cleared). Persisted through
  /// [AsrSecretSaveJournal], so a restart keeps preparation blocked until a
  /// save with a key operation succeeds and the marker is gone.
  bool _secretSavePending = false;

  // Profile runtime state. `_profilesEnabled` is true only for the
  // production singleton or tests that inject a profile store/transaction; the
  // legacy testing constructor keeps its exact pre-profile semantics.
  AsrProfilesDocument _profilesDocument = AsrProfilesDocument.empty;
  bool _profilesLoaded = false;
  bool _profileBlocked = false;
  bool _profileUnsupportedSchema = false;
  bool _profileCorrupt = false;
  bool _profileMigrationFallback = false;
  String? _lastProfileId;
  String? _profileSecretCacheKey;
  AsrSecretBundle? _profileSecretCache;
  String? _profileSecretCacheError;

  /// In-memory runtime copy of an active local engine profile: it carries the
  /// engine's loopback base URL and the per-spawn token. Never persisted and
  /// never exposed through [activeProfile] or [profilesDocument].
  AsrProfile? _localRuntimeProfile;
  int _localEngineKeepReadyCount = 0;
  VoidCallback? _localEngineHealthListener;
  VoidCallback? _localEngineModelListener;
  TranscriptionEngineService? _boundLocalEngineService;
  TranscriptionModelStore? _boundLocalModelStore;
  final Map<String, MemoryAsrSecretBundleStore> _profileMemoryStores =
      <String, MemoryAsrSecretBundleStore>{};

  /// Credential version serial per credential scope, for destination
  /// identity. Only incremented when the credential material behind a scope
  /// actually changes; entries are kept after a profile is deleted so a
  /// same-id recreation never reuses a version.
  final Map<String, int> _credentialSerials = <String, int>{};

  /// Credential version serial for the pre-profile legacy key store.
  int _legacyCredentialSerial = 0;

  /// Non-empty credential values remembered for log redaction. Kept across
  /// cache invalidation so late error text from a previous profile still
  /// cannot leak a secret after switching profiles.
  final Set<String> _redactionSecrets = <String>{};

  void _rememberSecrets(Iterable<String> values) {
    for (final value in values) {
      if (value.length < 4) continue;
      _redactionSecrets.add(value);
      if (_redactionSecrets.length > 32) {
        _redactionSecrets.remove(_redactionSecrets.first);
      }
    }
  }

  String _redactSensitive(String message, {Iterable<String> extra = const []}) {
    final secrets = <String>{
      if (_apiKey != null && _apiKey!.isNotEmpty) _apiKey!,
      ..._redactionSecrets,
      ...extra,
    };
    return redactAsrSecretText(message, secrets: secrets);
  }

  /// Bumped when [applySettings] starts, around the key backend operation, and
  /// around every settings commit (URL-only saves included). An in-flight
  /// prepare compares it before each request and before publishing its
  /// transport decision, so credentials/transport verified for the old
  /// configuration are never used for the new one.
  int _credentialsEpoch = 0;

  _Transport _transport = _Transport.none;
  bool _transportPrepared = false;
  Future<_Preparation>? _preparing;
  bool _autoDowngradeToBatch = false;
  _TransportNote? _transportNote;

  bool _started = false;
  bool _shuttingDown = false;
  Future<void>? _stopping;

  /// A 「发送测试音频」 upload is in flight. Guards re-entry only; it never
  /// gates takes, the live switch or shutdown.
  bool _testing = false;

  final Map<int, _TakeSessionHandle> _sessions = <int, _TakeSessionHandle>{};
  final Map<int, int?> _fileIds = <int, int?>{};
  final List<_PendingTake> _pending = <_PendingTake>[];

  /// Inside the app sandbox this lands in
  /// ~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/
  final File _logFile = File(AppPaths.logsPath('soundcore-asr.log'));

  File get logFile => _logFile;

  /// Last loaded/applied configuration (never contains the API key).
  AsrSettings get settings => _settings;

  /// Whether the most recent (completed) [setEnabled] write failed. The
  /// controller checks this after awaiting [setEnabled] before publishing a
  /// new runtime switch state.
  bool get lastEnabledSaveFailed => _lastEnabledSaveFailed;
  bool _lastEnabledSaveFailed = false;

  /// Latest toggle intent requested while an [applySettings] save is in flight.
  bool? _pendingToggleIntent;
  int _pendingToggleCount = 0;

  /// Backend currently holding the key, once resolved. Null before the first
  /// probe/save in this process.
  AsrSecretBackend? get secretBackend => _secretStore?.backend;

  void _log(String message) {
    final safe = _redactSensitive(message);
    final sink = _logSink;
    if (sink != null) {
      sink(safe);
      return;
    }
    debugPrint(safe);
    try {
      _logFile.parent.createSync(recursive: true);
      if (_logFile.existsSync() && _logFile.lengthSync() > 1024 * 1024) {
        _logFile.writeAsStringSync('');
      }
      _logFile.writeAsStringSync(
        '${DateTime.now().toIso8601String()} $safe\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
      // Logging must never take the recording path down.
    }
  }

  // ── Settings ─────────────────────────────────────────────────────────

  /// Loads and applies the persisted configuration.
  ///
  /// This is local-only (no network): it validates the URL and updates the
  /// switch's availability so the settings page can render without probing.
  /// The Keychain is read lazily by [probe]/[start].
  ///
  /// The secret-save journal is re-read on every load, so a save interrupted
  /// in an earlier process keeps [probe]/[start] blocked after a restart.
  Future<AsrSettings> loadSettings() => profilesEnabled
      ? _loadSettingsWithProfiles(publishHealth: true)
      : _loadSettings(publishHealth: true);

  /// Persists the master switch without touching a running session.
  ///
  /// Called by the settings toggle after [probe]/[start]/[stop]; keeping the
  /// write here avoids re-reading and rewriting the whole file from the
  /// controller and keeps the in-memory snapshot in sync.
  Future<void> setEnabled(bool enabled) {
    _pendingToggleIntent = enabled;
    _pendingToggleCount++;
    final job = _SettingsJob.enabled(enabled);
    _enqueueSettingsJob(job);
    return job.enabledDone.future;
  }

  /// Opens a one-shot upload handle for an already-saved local file.
  ///
  /// Deliberately does **not** call [loadSettings]: that method publishes
  /// health for the live switch, and local transcription must not change it.
  /// Only the already-loaded [_settings]/[_endpoint] snapshot is read; the key
  /// is resolved through the same [_ensureKey] path as the live path (so the
  /// backend/probing rules cannot drift). No request is sent and no take,
  /// session, event or socket is touched.
  Future<AsrLocalOpen> openLocalTranscription() async {
    final epoch = _credentialsEpoch;
    if (profilesEnabled && !_profilesLoaded) {
      await loadProfiles(publishHealth: false);
      await _syncLegacySettingsFromProfiles(publishHealth: false);
    }
    // Captured once for this handle so every request of one file stays bound
    // to the destination that was current when it opened.
    final destination = localTranscriptionDestination;
    if (profilesEnabled && _profilesLoaded) {
      final l = AppL10n.current;
      if (_profileUnsupportedSchema) {
        return AsrLocalOpen.unavailable(l.settingsAsrProfileUnsupportedSchema);
      }
      if (_profileCorrupt) {
        return AsrLocalOpen.unavailable(l.settingsAsrProfileCorrupt);
      }
      if (_profileBlocked) {
        return AsrLocalOpen.unavailable(l.settingsAsrProfileBlocked);
      }
      if (_secretSavePending) {
        return AsrLocalOpen.unavailable(l.asrSecretKeyStateUnconfirmed);
      }
      final profile = _runtimeActiveProfile;
      if (profile == null) {
        return AsrLocalOpen.unavailable(
          _profilesDocument.profiles.isEmpty
              ? l.asrHealthNotConfigured
              : l.settingsAsrErrorNotConfigured,
        );
      }
      final adapter = AsrProviderRegistry.byId(profile.provider);
      if (adapter == null) {
        return AsrLocalOpen.unavailable(l.settingsAsrErrorNotConfigured);
      }
      if (adapter.capabilities.requiresBaseUrl &&
          profile.baseUrl.trim().isEmpty) {
        return AsrLocalOpen.unavailable(l.settingsAsrErrorNotConfigured);
      }
      final supportsLocalFile =
          profile.provider == AsrProviderIds.doubaoStream ||
          profile.provider == AsrProviderIds.xfyunIat ||
          profile.provider == AsrProviderIds.xfyunLfasr ||
          adapter.capabilities.supportsBatch ||
          (adapter.capabilities.supportsStream &&
              adapter.capabilities.fileViaStream);
      if (!supportsLocalFile) {
        return AsrLocalOpen.unavailable(
          _renderAsrErrorKey(AsrErrorKeys.localFileNotSupported),
        );
      }
      if (destination == null) {
        // No usable destination identity: fail closed before any client is
        // built. A rejected non-empty active-profile address reports the
        // invalid-URL reason; every other state already returned above.
        final invalidBaseUrl =
            !AsrLocalEngineProfile.matches(profile) &&
            profile.baseUrl.trim().isNotEmpty &&
            normalizedAsrBaseUrl(profile.baseUrl) == null;
        return AsrLocalOpen.unavailable(
          invalidBaseUrl
              ? l.asrHealthInvalidUrl
              : l.settingsAsrErrorNotConfigured,
        );
      }
      final isLocalEngine = AsrLocalEngineProfile.matches(profile);
      // Plain inference profiles (provider inference without the local engine
      // option) must parse the structured reply too, so they use the profile
      // path's bounded runner. Their whole-file runner stays absent and the
      // text-only upload keeps the legacy transport.
      final isPlainInference =
          profile.provider == AsrProviderIds.inference && !isLocalEngine;
      if (_usesProfileAdapterProvider(profile.provider) ||
          isLocalEngine ||
          isPlainInference) {
        final profileId = profile.id;
        final secret = await _readBundleForProfile(profile, useCache: true);
        final blocked = _credentialsBlocked(epoch);
        if (blocked != null ||
            _profileBlocked ||
            _secretSavePending ||
            _runtimeActiveProfile?.id != profileId) {
          return AsrLocalOpen.unavailable(
            blocked?.reason ?? l.asrSecretKeyStateUnconfirmed,
          );
        }
        if (secret.error != null) {
          return AsrLocalOpen.unavailable(secret.error!);
        }
        if (!adapter.secretSchema.isComplete(profile, secret.bundle)) {
          return AsrLocalOpen.unavailable(
            l.settingsAsrProfileCredentialMissing,
          );
        }
        final bundle = secret.bundle;
        var effectiveProfile = profile;
        var secretValues = bundle.values.toList(growable: false);
        if (isLocalEngine) {
          final resolution = await _resolveLocalEngineProfile(
            profile,
            forOffline: true,
          );
          final blockedAfter = _credentialsBlocked(epoch);
          if (blockedAfter != null ||
              _profileBlocked ||
              _secretSavePending ||
              _runtimeActiveProfile?.id != profileId) {
            return AsrLocalOpen.unavailable(
              blockedAfter?.reason ?? l.asrSecretKeyStateUnconfirmed,
            );
          }
          if (!resolution.ok) {
            final rendered = _renderAsrErrorKey(resolution.failureKey!);
            return AsrLocalOpen.unavailable(
              rendered.isEmpty ? l.settingsAsrErrorUnknown : rendered,
            );
          }
          effectiveProfile = resolution.profile!;
          _adoptLocalEngineRuntime(profile, effectiveProfile);
          final token = resolution.token;
          if (token != null && token.isNotEmpty) {
            secretValues = <String>[...secretValues, token];
          }
        }
        return AsrLocalOpen.ready(
          AsrLocalClient._(
            // A plain inference upload keeps the text-only legacy transport.
            endpoint: isPlainInference ? _endpoint : null,
            bearer: bundle.apiKey.isEmpty ? null : bundle.apiKey,
            settings: _settings,
            http: _httpClient,
            secretValues: secretValues,
            destination: destination,
            profileRunner: isPlainInference
                ? null
                : (pcm16k, callbacks) => _runProfileLocalTranscription(
                    effectiveProfile,
                    adapter,
                    bundle,
                    pcm16k,
                    callbacks,
                  ),
            boundedRunner: (file, callbacks) =>
                _runProfileLocalTranscriptionBounded(
                  effectiveProfile,
                  adapter,
                  bundle,
                  file,
                  callbacks,
                ),
          ),
        );
      }
    }
    final endpoint = _endpoint;
    if (endpoint == null) {
      final l = AppL10n.current;
      return AsrLocalOpen.unavailable(
        _settings.baseUrl.trim().isEmpty
            ? l.asrHealthNotConfigured
            : l.asrHealthInvalidUrl,
      );
    }
    if (destination == null) {
      // Fail closed instead of building a client without an identity.
      final l = AppL10n.current;
      return AsrLocalOpen.unavailable(
        profilesEnabled
            ? l.settingsAsrErrorNotConfigured
            : (_settings.baseUrl.trim().isEmpty
                  ? l.asrHealthNotConfigured
                  : l.asrHealthInvalidUrl),
      );
    }
    final keyError = await _ensureKey();
    if (keyError != null) return AsrLocalOpen.unavailable(keyError);
    final blocked = _credentialsBlocked(epoch);
    if (blocked != null) return AsrLocalOpen.unavailable(blocked.reason);
    return AsrLocalOpen.ready(
      AsrLocalClient._(
        endpoint: endpoint,
        bearer: _apiKey,
        settings: _settings,
        http: _httpClient,
        destination: destination,
        secretValues: _apiKey == null || _apiKey!.isEmpty
            ? const <String>[]
            : <String>[_apiKey!],
      ),
    );
  }

  /// Uploads one short synthetic WAV to the **given form values** and reports
  /// what the service did with it.
  ///
  /// This is the settings page's 「发送测试音频」 action. It works on a
  /// candidate configuration that was never saved, so it deliberately does not
  /// require [_settings] to match [baseUrl] — but a stored key is only used
  /// when the normalized address equals the saved one; for any other address
  /// the user must type that service's key.
  ///
  /// It creates no take/session, never touches PcmTap, health, healthDetail,
  /// events, `_transportNote` or the settings file, and never calls
  /// [_onBatchUploadVerified]. One call = at most one POST. The only HTTP
  /// primitives are [AsrHttpClient.transcribeWav] (OpenAI-compatible) and
  /// [AsrHttpClient.transcribeInferenceWav] (native `/inference`); the only key
  /// resolution is [_ensureKey].
  Future<AsrTranscriptionTestResult> testTranscription({
    required String baseUrl,
    required String model,
    required String language,
    required int timeoutMs,
    String? apiKey,
    AsrApiProtocol protocol = AsrApiProtocol.openAi,
  }) async {
    final l = AppL10n.current;
    if (_testing) {
      return AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.busy,
        message: l.asrTestBusy,
      );
    }
    _testing = true;
    try {
      final epoch = _credentialsEpoch;
      final endpoint = AsrEndpoint.tryParse(baseUrl);
      if (endpoint == null) {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.invalidUrl,
          message: l.asrErrorInvalidUrl,
        );
      }
      if (profilesEnabled && _profileBlocked) {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.keyUnavailable,
          message: l.settingsAsrProfileBlocked,
        );
      }
      if (_secretSavePending) {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.keyUnavailable,
          message: l.asrSecretKeyStateUnconfirmed,
        );
      }
      final formKey = apiKey?.trim() ?? '';
      String? bearer;
      if (formKey.isNotEmpty) {
        if (!isAsrKeyHeaderSafe(formKey)) {
          return AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.keyUnavailable,
            message: l.asrSecretInvalidKeyFormat,
          );
        }
        bearer = formKey;
      } else {
        if (!_settingsLoaded) {
          // The controller loads settings at startup; a direct test call still
          // must resolve the saved address and key reference fail-closed. Keep
          // this read side-effect free for health and healthDetail.
          await _loadSettings(publishHealth: false);
        }
        // A stored key is only reused for the address it was saved for. With
        // no saved key at all there is nothing to leak, so an unsaved local
        // service can be tested anonymously.
        final hasSavedKey = (_settings.apiKeyRef ?? '').isNotEmpty;
        if (hasSavedKey &&
            normalizedAsrBaseUrl(baseUrl) !=
                normalizedAsrBaseUrl(_settings.baseUrl)) {
          return AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.keyRequired,
            message: l.asrTestNewAddressNeedsKey,
          );
        }
        final keyError = await _ensureKey();
        if (keyError != null) {
          return AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.keyUnavailable,
            message: keyError,
          );
        }
        if (_credentialsBlocked(epoch) != null) {
          return AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.stale,
            message: l.asrSecretKeyStateUnconfirmed,
          );
        }
        bearer = _apiKey;
      }

      final timeout = timeoutMs.clamp(
        AsrSettings.minTimeoutMs,
        AsrSettings.maxTimeoutMs,
      );
      AsrTranscriptionTestResult result;
      try {
        final wavBytes = buildWav16k(buildAsrTestPcm16k());
        final text = protocol == AsrApiProtocol.inference
            ? await _httpClient.transcribeInferenceWav(
                endpoint.inferenceUri,
                wavBytes: wavBytes,
                bearer: bearer,
                language: language,
                timeout: Duration(milliseconds: timeout),
              )
            : await _httpClient.transcribeWav(
                endpoint.transcriptionsUri,
                wavBytes: wavBytes,
                bearer: bearer,
                model: model,
                language: language,
                timeout: Duration(milliseconds: timeout),
              );
        if (_credentialsBlocked(epoch) != null) {
          result = AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.stale,
            message: l.asrSecretKeyStateUnconfirmed,
          );
        } else {
          result = _mapTranscriptionTestText(text);
        }
      } on AsrTransportException catch (error) {
        result = _mapTranscriptionTestError(error, timeoutMs: timeout);
      } catch (_) {
        // The upload primitives only throw AsrTransportException; keep any
        // unexpected failure classified and body-free instead of surfacing it
        // raw.
        result = AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.network,
          message: l.asrTestRequestFailed,
        );
      }
      _log('[ASR] transcribe test: ${result.kind.name}');
      return result;
    } finally {
      _testing = false;
    }
  }

  /// Maps a 2xx body onto success/emptyText/notText.
  ///
  /// [AsrHttpClient.transcribeWav] returns the whole body when JSON has no
  /// `text` field, so an error object would otherwise look like a transcript.
  static AsrTranscriptionTestResult _mapTranscriptionTestText(String raw) {
    final l = AppL10n.current;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.emptyText,
        message: l.asrTestEmptyText,
      );
    }
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      return AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.notText,
        message: l.asrTestNotText,
      );
    }
    final clean = trimmed
        .replaceAll(RegExp(r'[\u0000-\u001F\u007F]+'), ' ')
        .trim();
    final text = clean.length > 500 ? '${clean.substring(0, 500)}…' : clean;
    return AsrTranscriptionTestResult(
      kind: AsrTranscriptionTestKind.success,
      message: l.asrTestSuccess,
      text: text,
    );
  }

  /// Fixed, actionable copy per failure. [AsrTransportException.message] is
  /// only reused for network failures (it is already redacted); HTTP failures
  /// never echo the response body.
  static AsrTranscriptionTestResult _mapTranscriptionTestError(
    AsrTransportException error, {
    required int timeoutMs,
  }) {
    final l = AppL10n.current;
    switch (error.kind) {
      case AsrTransportFailure.auth:
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.authFailed,
          statusCode: error.statusCode,
          message: l.asrTestAuthFailed('${error.statusCode ?? '401/403'}'),
        );
      case AsrTransportFailure.http:
        final code = error.statusCode;
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.httpFailure,
          statusCode: code,
          message: switch (code) {
            400 => l.asrTestHttp400,
            404 => l.asrTestHttp404,
            413 => l.asrTestHttp413,
            415 => l.asrTestHttp415,
            422 => l.asrTestHttp422,
            429 => l.asrTestHttp429,
            _ =>
              code != null && code >= 500
                  ? l.asrTestHttpServerError(code)
                  : l.asrTestHttpRejected('${code ?? '?'}'),
          },
        );
      case AsrTransportFailure.timeout:
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.timeout,
          message: l.asrTestTimeout(timeoutMs),
        );
      case AsrTransportFailure.network:
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.network,
          message: redactAsrSecretText(error.message),
        );
    }
  }

  /// Saves settings and, when the service is running, reconnects with the new
  /// configuration. The API key is written to the backend selected by
  /// `apiKeyRef` (or the availability chain on first save) and never enters the
  /// settings JSON.
  ///
  /// The write is a small transaction with a durable journal
  /// ([AsrSecretSaveJournal]):
  ///  1. a save that carries a key operation first marks the journal;
  ///  2. `asr_settings.json` is written while the key backend is untouched;
  ///  3. only then is the key written or cleared;
  ///  4. a confirmed key operation commits the in-memory state and clears the
  ///     journal.
  ///
  /// There is no rollback of the previous key. Every step that cannot be
  /// confirmed keeps the journal (or the in-memory pending flag) set, reports
  /// `ok: false`, and makes [probe]/[start] refuse to send any request until
  /// the user saves again with a key operation.
  ///
  /// Saves are queued: the settings page allows repeated taps, and two
  /// transactions running at once would write the same `asr_settings.json.tmp`,
  /// rename each other's temp file and leave the file and the in-memory
  /// snapshot at whichever save won. Queueing keeps call order and makes the
  /// last save the final state.
  Map<String, Object?>? _pendingLegacyProfileOptions;

  /// Non-secret preset options (for example `fieldProfile`) carried into the
  /// profile row synced by the next legacy save. Kept out of [applySettings]'s
  /// public signature so existing fakes/overrides stay source compatible.
  void setPendingLegacyProfileOptions(Map<String, Object?>? options) {
    _pendingLegacyProfileOptions = options;
  }

  Future<AsrSettingsApplyResult> applySettings(
    AsrSettings candidate, {
    String? apiKey,
    bool clearKey = false,
  }) {
    // Invalidate prepares that read credentials before this save, even while
    // it is still waiting behind another one.
    _credentialsEpoch++;
    final bool? toggleIntent = _pendingToggleCount > 0
        ? _pendingToggleIntent
        : null;
    final profileOptions = _pendingLegacyProfileOptions;
    _pendingLegacyProfileOptions = null;
    final job = _SettingsJob.apply(
      candidate,
      apiKey: apiKey,
      clearKey: clearKey,
      enabledOverride: toggleIntent,
      profileOptions: profileOptions,
    );
    _enqueueSettingsJob(job);
    return job.result.future;
  }

  /// Whether a settings transaction is currently running.
  bool _settingsApplyBusy = false;

  /// Saves waiting for the running transaction, oldest first.
  final Queue<_SettingsJob> _settingsApplyQueue = Queue<_SettingsJob>();

  Future<AsrSettingsApplyResult> _applySettingsLocked(
    AsrSettings candidate, {
    String? apiKey,
    bool clearKey = false,
    bool? enabledOverride,
    Map<String, Object?>? profileOptions,
  }) async {
    final l = AppL10n.current;
    // Invalidate prepares that read credentials before this save. Bumped again
    // around the key backend operation below.
    _credentialsEpoch++;
    var next = candidate.copyWith(
      baseUrl: candidate.baseUrl.trim(),
      chunkSeconds: candidate.chunkSeconds,
      timeoutMs: candidate.timeoutMs,
    );
    if (next.baseUrl.isNotEmpty && normalizedAsrBaseUrl(next.baseUrl) == null) {
      return AsrSettingsApplyResult(
        ok: false,
        message: l.asrErrorInvalidUrl,
        settings: _settings,
        backend: _secretStore?.backend,
      );
    }
    next = next.copyWith(baseUrl: normalizedAsrBaseUrl(next.baseUrl) ?? '');
    // An empty URL means "not configured": never persist enabled=true without
    // a service to talk to. A toggle requested while this save was queued
    // overrides a stale candidate flag.
    final requestedEnabled = enabledOverride ?? next.enabled;
    next = next.copyWith(enabled: requestedEnabled && next.hasBaseUrl);

    final newKey = apiKey?.trim() ?? '';
    final hasNewKey = newKey.isNotEmpty;
    if (hasNewKey && !isAsrKeyHeaderSafe(newKey)) {
      _log('[ASR] settings save rejected: invalid API Key format');
      return AsrSettingsApplyResult(
        ok: false,
        message: l.asrErrorInvalidKeyNotSaved(l.asrSecretInvalidKeyFormat),
        settings: _settings,
        backend: _secretStore?.backend,
      );
    }
    final keyOp = hasNewKey || clearKey;

    // A marker left by an earlier attempt means the settings file and the key
    // backend may disagree. The record (not just its existence) is needed:
    // after a failed clear the settings file already says `apiKeyRef: null`,
    // so a retry after `loadSettings` can only learn the old backend from here.
    final readRecord = await _saveJournal.read();
    if (readRecord != null) _saveJournalRecord = readRecord;
    final pendingRecord =
        readRecord ?? (_secretSavePending ? _saveJournalRecord : null);
    // A v2 profile marker must never be overwritten by a legacy v1 save:
    // resolve it through the profile Hub (retry/discard) first.
    if (pendingRecord?.isV2 ?? false) {
      _profileBlocked = true;
      _secretSavePending = true;
      return AsrSettingsApplyResult(
        ok: false,
        message: l.settingsAsrProfileBlocked,
        settings: _settings,
        backend: _secretStore?.backend,
      );
    }
    final hadPending = _secretSavePending || readRecord != null;
    if (hadPending) _secretSavePending = true;
    if (hadPending && !keyOp) {
      return AsrSettingsApplyResult(
        ok: false,
        message: l.asrSecretPendingSaveRequiresKey,
        settings: _settings,
        backend: _secretStore?.backend,
      );
    }

    AsrSecretStore? keyStore;
    String? targetRef = next.apiKeyRef;
    String? journalTargetRef;
    var journalOp = AsrSecretSaveRecord.opWrite;
    if (hasNewKey) {
      final ref = next.apiKeyRef;
      if (ref != null && ref.isNotEmpty && backendForSecretRef(ref) == null) {
        // An unknown ref is a corrupt/legacy setting: never guess a backend.
        return AsrSettingsApplyResult(
          ok: false,
          message: l.asrSecretUnsupportedBackend(ref),
          settings: _settings,
          backend: _secretStore?.backend,
        );
      }
      keyStore = await _openStoreForWrite(ref);
      // The settings file must name the backend that will hold the key before
      // the key write happens, so the persisted ref can never point elsewhere.
      targetRef = keyStore.backend.wireName;
      journalTargetRef = targetRef;
    } else if (clearKey) {
      // `_settings.apiKeyRef` is not enough: after a failed clear the settings
      // file (and therefore a restarted service) already has ref=null. The
      // journal names the backend the failed clear targeted. If both are
      // unknown the operation is unconfirmable and must stay fail-closed.
      final ref = pendingRecord?.targetRef ?? _settings.apiKeyRef;
      if (hadPending && (ref == null || ref.isEmpty)) {
        return AsrSettingsApplyResult(
          ok: false,
          message: l.asrSecretClearTargetUnknown,
          settings: _settings,
          backend: _secretStore?.backend,
        );
      }
      if (ref != null && ref.isNotEmpty && backendForSecretRef(ref) == null) {
        return AsrSettingsApplyResult(
          ok: false,
          message: l.asrSecretUnsupportedBackendClear(ref),
          settings: _settings,
          backend: _secretStore?.backend,
        );
      }
      keyStore = await _openStoreForClear(ref);
      targetRef = null;
      journalOp = AsrSecretSaveRecord.opClear;
      journalTargetRef = ref;
    }
    next = next.copyWith(apiKeyRef: targetRef);

    if (keyOp) {
      final marked = await _saveJournal.mark(
        op: journalOp,
        targetRef: journalTargetRef,
      );
      if (!marked) {
        // Nothing has changed yet: no settings, no key. The previous record
        // (if any) stays on disk, so pending remains fail-closed.
        _log('[ASR] secret-save journal mark failed; settings/key unchanged');
        return AsrSettingsApplyResult(
          ok: false,
          message: l.asrSecretJournalMarkFailed,
          settings: _settings,
          backend: _secretStore?.backend,
        );
      }
      _saveJournalRecord = AsrSecretSaveRecord(
        op: journalOp,
        targetRef: journalTargetRef,
      );
    }

    try {
      // The key backend is untouched here: if this fails, the previous
      // settings/key pair is still intact.
      await _settingsSaver(next);
    } catch (error) {
      var journalCleared = false;
      if (!hadPending) {
        // The marker was created for this attempt only; drop it when possible.
        journalCleared = await _saveJournal.clear();
        if (journalCleared) _saveJournalRecord = null;
      }
      if (hadPending || !journalCleared) _secretSavePending = true;
      final safeError = redactAsrSecretText('$error', secret: newKey);
      _log(
        '[ASR] settings save failed'
        '${keyStore == null ? "" : " (key target ${keyStore.backend.wireName})"}: '
        '$safeError',
      );
      final String message;
      if (hadPending) {
        message = l.asrErrorSaveFailedPending(
          safeError,
          l.asrSecretPendingSaveRequiresKey,
        );
      } else if (journalCleared) {
        message = l.asrErrorSaveFailed(safeError);
      } else {
        message = l.asrErrorSaveFailedJournal(safeError);
      }
      return AsrSettingsApplyResult(
        ok: false,
        message: message,
        settings: _settings,
        backend: _secretStore?.backend,
      );
    }

    var keyWritten = false;
    var keyCleared = false;
    if (hasNewKey) {
      final store = keyStore!;
      _credentialsEpoch++;
      final saved = await _writeSecretSafe(store, newKey);
      _credentialsEpoch++;
      if (!saved) {
        // The Keychain may have timed out after storing the value. Deleting
        // the new backend could destroy a key the user wants, and "restoring"
        // an old key would rely on the same uncertain read, so keep the journal
        // and refuse to use any credential until the user saves again.
        _secretSavePending = true;
        _log(
          '[ASR] key write unconfirmed (${store.backend.wireName}); '
          'journal kept, preparation stays blocked',
        );
        return AsrSettingsApplyResult(
          ok: false,
          message: l.asrSecretKeySaveUnconfirmed,
          settings: _settings,
          backend: store.backend,
        );
      }
      keyWritten = true;
    } else if (clearKey && keyStore != null) {
      final store = keyStore;
      _credentialsEpoch++;
      final deleted = await _deleteSecretSafe(store);
      _credentialsEpoch++;
      if (!deleted) {
        _secretSavePending = true;
        _log(
          '[ASR] key clear unconfirmed (${store.backend.wireName}); '
          'journal kept, preparation stays blocked',
        );
        return AsrSettingsApplyResult(
          ok: false,
          message: l.asrSecretKeySaveUnconfirmed,
          settings: _settings,
          backend: store.backend,
        );
      }
      keyCleared = true;
    }

    // The settings file and the key backend are consistent now. Commit the
    // in-memory view, then clear the journal; only a confirmed clear un-blocks
    // preparation.
    //
    // The epoch is bumped on both sides of the commit for *every* save,
    // including URL-only saves. A prepare that started while the settings file
    // was being written captured the old endpoint/credential and must fail its
    // final check instead of publishing `_transportPrepared` for old.example
    // after the new URL is committed.
    _credentialsEpoch++;
    _settings = next;
    _settingsLoaded = true;
    _endpoint = AsrEndpoint.tryParse(next.baseUrl);
    _transportPrepared = false;
    _transport = _Transport.none;
    _autoDowngradeToBatch = false;
    _transportNote = null;
    if (keyStore != null) {
      _secretStore = keyStore;
      _secretStoreRef = keyStore.backend.wireName;
    }
    // Legacy credential version: a committed key write bumps only when its
    // value differs from the previously cached key (an identical re-save is
    // not a change); a committed clear always bumps because the stored key
    // was deleted even when the in-memory cache was already empty. Non-key
    // settings saves and failed or rejected saves never bump.
    final previousApiKey = _apiKey;
    if (keyWritten) {
      _apiKey = newKey;
      _apiKeyLoaded = true;
      _apiKeyError = null;
      _rememberSecrets(<String>[newKey]);
      if (newKey != previousApiKey) _legacyCredentialSerial++;
    } else if (keyCleared) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = null;
      _legacyCredentialSerial++;
    }
    if (profilesEnabled) {
      _invalidateProfileCredentials();
      _credentialsEpoch++;
      _preparing = null;
    }
    _credentialsEpoch++;

    if (keyOp) {
      final cleared = await _saveJournal.clear();
      if (!cleared) {
        _secretSavePending = true;
        _log(
          '[ASR] settings saved but secret-save journal could not be cleared; '
          'preparation stays blocked',
        );
        _applyConfiguredHealth();
        return AsrSettingsApplyResult(
          ok: false,
          message: l.asrErrorJournalClearFailed,
          settings: next,
          backend: _secretStore?.backend,
        );
      }
      _secretSavePending = false;
      _saveJournalRecord = null;
    }

    if (profilesEnabled) {
      await _syncCompatProfileFromLegacy(next, profileOptions: profileOptions);
      _invalidateProfileCredentials();
      _credentialsEpoch++;
      _preparing = null;
    }
    if (_started) {
      await _restartForNewSettings();
    } else {
      _applyConfiguredHealth();
    }

    final backend = keyStore?.backend ?? _secretStore?.backend;
    final String message;
    if (keyWritten) {
      // The success notice describes this save's key operation, not a cached
      // backend from an earlier probe.
      message = switch (keyStore!.backend) {
        AsrSecretBackend.file => l.asrServiceSavedKeyFile,
        AsrSecretBackend.memory => l.asrServiceSavedKeyMemory,
        AsrSecretBackend.keychain => l.asrServiceSavedKeyKeychain,
      };
    } else if (keyCleared) {
      message = l.asrServiceSavedKeyCleared(
        keyStore?.backend.label ?? l.asrSecretBackendFallback,
      );
    } else {
      message = next.hasBaseUrl ? l.asrServiceSaved : l.asrServiceSavedNeedsUrl;
    }
    return AsrSettingsApplyResult(
      ok: true,
      message: message,
      settings: next,
      backend: backend,
    );
  }

  /// Probes the service (HTTP `/health`, falling back to `/v1/models`) and
  /// updates health. Never spawns a process itself and never blocks recording.
  ///
  /// Any unexpected failure (TLS handshake, secret-store I/O, malformed
  /// response) is contained here: health lands on [AsrServiceHealth.failed]
  /// with an `error` event, never stuck on `starting`, and nothing is thrown to
  /// the settings page.
  Future<AsrAvailability> probe() async {
    try {
      await loadSettings();
      // An explicit probe re-tries the WebSocket once even after an auto
      // downgrade. Take-time session_lost still keeps the batch fallback for
      // the next take; only this user-visible "check again" resets it.
      _autoDowngradeToBatch = false;
      if (profilesEnabled) {
        final l = AppL10n.current;
        if (_profileUnsupportedSchema || _profileCorrupt || _profileBlocked) {
          final reason = _profileUnsupportedSchema
              ? l.settingsAsrProfileUnsupportedSchema
              : _profileCorrupt
              ? l.settingsAsrProfileCorrupt
              : l.settingsAsrProfileBlocked;
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
          return AsrAvailability.unavailable(reason);
        }
        if (_secretSavePending) {
          final reason = l.asrSecretKeyStateUnconfirmed;
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
          return AsrAvailability.unavailable(reason);
        }
        final profile = _runtimeActiveProfile;
        if (profile == null) {
          final reason = _profilesDocument.profiles.isEmpty
              ? l.asrHealthNotConfigured
              : l.settingsAsrErrorNotConfigured;
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
          return AsrAvailability.unavailable(reason);
        }
        final epoch = _credentialsEpoch;
        final profileId = profile.id;
        final adapter = AsrProviderRegistry.byId(profile.provider);
        if (adapter == null) {
          final reason = l.settingsAsrErrorNotConfigured;
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
          return AsrAvailability.unavailable(reason);
        }
        final secret = await _readBundleForProfile(profile, useCache: true);
        if (_runtimeActiveProfile?.id != profileId ||
            _credentialsBlocked(epoch) != null) {
          final reason = l.asrSecretKeyStateUnconfirmed;
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
          return AsrAvailability.unavailable(reason);
        }
        if (secret.error != null) {
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(secret.error);
          return AsrAvailability.unavailable(secret.error!);
        }
        if (!adapter.secretSchema.isComplete(profile, secret.bundle)) {
          final reason = l.settingsAsrProfileCredentialMissing;
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
          return AsrAvailability.unavailable(reason);
        }
        if (adapter.capabilities.requiresBaseUrl &&
            profile.baseUrl.trim().isEmpty) {
          final reason = l.settingsAsrErrorNotConfigured;
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
          return AsrAvailability.unavailable(reason);
        }
        if (adapter.plan(profile) == AsrPreparationPlan.none) {
          _transport = _profileTransportFor(profile, adapter);
          _transportPrepared = true;
          _transportNote = null;
          _setHealth(
            _started ? AsrServiceHealth.ready : AsrServiceHealth.stopped,
          );
          _setDetail(l.asrHealthAvailable(_transportLabel()));
          _flushPendingTakes();
          return const AsrAvailability.ok();
        }
      }
      final activeProfile = profilesEnabled && _profilesLoaded
          ? _runtimeActiveProfile
          : null;
      final localEngineActive =
          activeProfile != null && AsrLocalEngineProfile.matches(activeProfile);
      final endpoint = _endpoint;
      if (endpoint == null && !localEngineActive) {
        final l = AppL10n.current;
        final reason = _settings.baseUrl.trim().isEmpty
            ? l.asrHealthNotConfigured
            : l.asrHealthInvalidUrl;
        _setHealth(AsrServiceHealth.unavailable);
        _setDetail(reason);
        return AsrAvailability.unavailable(reason);
      }
      _setHealth(AsrServiceHealth.starting);
      _setDetail(AppL10n.current.asrHealthChecking);
      final prepared = await _prepareTransport(force: true);
      if (!prepared.ok) {
        final failed = !prepared.configError;
        _setHealth(
          failed ? AsrServiceHealth.failed : AsrServiceHealth.unavailable,
        );
        _setDetail(prepared.reason);
        if (failed) _emitServiceError('probe_failed');
        _failPendingTakes('probe_failed');
        return AsrAvailability.unavailable(prepared.reason);
      }
      _setHealth(_started ? AsrServiceHealth.ready : AsrServiceHealth.stopped);
      _setDetail(
        _withTransportNote(
          AppL10n.current.asrHealthAvailable(_transportLabel()),
        ),
      );
      _flushPendingTakes();
      return const AsrAvailability.ok();
    } catch (error) {
      final safe = redactAsrSecretText('$error', secret: _apiKey);
      final reason = _failedHealthDetail(
        AppL10n.current.asrHealthCheckFailed(safe),
      );
      _log('[ASR] probe failed: $safe');
      _setHealth(AsrServiceHealth.failed);
      _setDetail(reason);
      _emitServiceError('probe_failed');
      _failPendingTakes('probe_failed');
      return AsrAvailability.unavailable(reason);
    }
  }

  // ── Lifecycle ────────────────────────────────────────────────────────

  /// Starts the client. Idempotent; a second call while running is a no-op.
  void start() {
    if (_shuttingDown || _started) return;
    _started = true;
    _setHealth(AsrServiceHealth.starting);
    _setDetail(AppL10n.current.asrHealthConnecting);
    unawaited(_startInternal());
  }

  /// Arms an active local engine profile for on-demand starts without
  /// spawning the helper or probing it.
  ///
  /// Used by the startup restore path: a persisted local engine profile must
  /// stay cold until a live take, test or file transcription actually asks
  /// for it. The service is marked started so takes can be opened, while the
  /// health stays `stopped` (configured, idle) so the settings page can still
  /// probe explicitly. Concurrent live takes resolve the engine inside their
  /// own session.
  void startLocalEngineOnDemand() {
    if (_shuttingDown || _started) return;
    final profile = profilesEnabled && _profilesLoaded
        ? _runtimeActiveProfile
        : null;
    if (profile == null || !AsrLocalEngineProfile.matches(profile)) return;
    _localRuntimeProfile = null;
    _endpoint = null;
    _transport = _Transport.batch;
    _transportPrepared = true;
    _transportNote = null;
    _started = true;
    _setHealth(AsrServiceHealth.stopped);
    _setDetail(
      AppL10n.current.asrHealthAvailable(AppL10n.current.asrConfigModeBatch),
    );
  }

  /// Stops the client and aborts every take session. Idempotent and awaitable;
  /// a later [start] opens fresh connections.
  Future<void> stop({Duration grace = const Duration(milliseconds: 400)}) {
    final pending = _stopping;
    if (pending != null) return pending;
    final operation = _stop(grace).whenComplete(() => _stopping = null);
    _stopping = operation;
    return operation;
  }

  /// Closes the HTTP client and event stream. Used by tests; production keeps
  /// the singleton for the app lifetime.
  @visibleForTesting
  Future<void> dispose() async {
    _unbindLocalEngineHealthHooks();
    await stop();
    if (_ownsHttpClient) _httpClient.close();
    await _events.close();
    _health.dispose();
    _healthDetail.dispose();
  }

  // ── Take protocol ────────────────────────────────────────────────────

  /// Opens a session for one take (positive App token or negative device
  /// token). If the service is still connecting the request is queued until
  /// [AsrServiceHealth.ready]; a new take never re-sends an old take's audio.
  void startTake(int takeToken, {int? fileId}) {
    if (!_started || _shuttingDown || takeToken == 0) return;
    // A pending secret save means the persisted settings may name a backend
    // that was never written/cleared. Never open a take (and never reuse the
    // cached key) until a save with a key operation resolves the marker.
    if (_secretSavePending) return;
    if (profilesEnabled && _profilesLoaded && _profileBlocked) return;
    _fileIds[takeToken] = fileId;
    final existing = _sessions[takeToken];
    if (existing != null) {
      existing.fileId = fileId;
      return;
    }
    final pending = _pending.where((item) => item.token == takeToken);
    if (pending.isNotEmpty) {
      pending.first.fileId = fileId;
      return;
    }
    final health = _health.value;
    if (health == AsrServiceHealth.starting) {
      _pending.add(_PendingTake(token: takeToken, fileId: fileId));
      return;
    }
    if (health != AsrServiceHealth.ready) {
      // Auto mode downgraded to batch after a lost stream; revive at the next
      // take boundary without requiring the user to toggle the switch. The
      // failed take has already been abandoned (no final), so this only lets
      // subsequent takes continue.
      if (health == AsrServiceHealth.failed &&
          _settings.mode == AsrMode.auto &&
          _autoDowngradeToBatch &&
          _endpoint != null) {
        _transport = _Transport.batch;
        _transportPrepared = true;
        _setHealth(AsrServiceHealth.ready);
        _setDetail(AppL10n.current.asrHealthStreamInterruptedBatch);
      } else if (_runtimeActiveProfile != null &&
          AsrLocalEngineProfile.matches(_runtimeActiveProfile!) &&
          (health == AsrServiceHealth.stopped ||
              health == AsrServiceHealth.failed)) {
        // On-demand local engine: an armed (idle) or previously failed profile
        // opens a take and lets its session resolve/start the helper lazily.
        // Resolution stays fail-closed and reports its own error; a single
        // missing model or crashed helper must not wedge every later take.
      } else {
        return;
      }
    }
    _beginTake(takeToken);
  }

  /// Binds the device file id locally. The protocol has no mid-session bind
  /// message, so this only annotates future [AsrEvent.fileId] values (the
  /// controller already falls back to take identity for finals).
  void bindFile(int takeToken, int fileId) {
    _fileIds[takeToken] = fileId;
    for (final item in _pending) {
      if (item.token == takeToken) item.fileId = fileId;
    }
    _sessions[takeToken]?.fileId = fileId;
  }

  /// Stops one take: drain the 17890 tail, send `{type:stop}` (stream) or flush
  /// the remaining chunk (batch), then wait for the final. Idempotent.
  void stopTake(int takeToken) {
    final index = _pending.indexWhere((item) => item.token == takeToken);
    if (index >= 0) {
      _pending.removeAt(index);
      _fileIds.remove(takeToken);
      return;
    }
    final session = _sessions[takeToken];
    if (session != null) unawaited(session.stop());
  }

  /// Actively closes the cloud stream session for a paused take while keeping
  /// the take itself alive. Audio buffered from PcmTap is retained and flushed
  /// after [resumeTake] reopens the provider session. No-op for legacy and
  /// batch sessions.
  void pauseTake(int takeToken) {
    final session = _sessions[takeToken];
    if (session is _ProfileTakeSession) session.pause();
  }

  /// Reopens the cloud stream session closed by [pauseTake] for the same take.
  void resumeTake(int takeToken) {
    final session = _sessions[takeToken];
    if (session is _ProfileTakeSession) session.resume();
  }

  // ── Preparation / health ─────────────────────────────────────────────

  Future<_Preparation> _prepareTransport({bool force = false}) {
    // Checked before any cache hit: an unresolved secret save (persisted or
    // in-memory) must never be served from a previously prepared transport.
    if (_secretSavePending) {
      return Future<_Preparation>.value(
        _Preparation.fail(
          AppL10n.current.asrSecretKeyStateUnconfirmed,
          configError: true,
        ),
      );
    }
    if (!force && _transportPrepared && _transport != _Transport.none) {
      return Future<_Preparation>.value(const _Preparation.ok());
    }
    final inFlight = _preparing;
    // The in-flight prepare re-checks pending/epoch before every request; it
    // resolves to a configError instead of sending a stale credential.
    if (inFlight != null) return inFlight;
    final epoch = _credentialsEpoch;
    final future = _doPrepare(epoch);
    _preparing = future;
    return future.whenComplete(() {
      if (identical(_preparing, future)) _preparing = null;
    });
  }

  /// Fail-closed guard for an in-flight preparation: `null` means "go on".
  ///
  /// A pending secret save, or any [applySettings] that started/bumped the
  /// credentials epoch after this prepare began, invalidates the prepare.
  _Preparation? _credentialsBlocked(int epoch) {
    if (_secretSavePending) {
      return _Preparation.fail(
        AppL10n.current.asrSecretKeyStateUnconfirmed,
        configError: true,
      );
    }
    if (epoch != _credentialsEpoch) {
      return _Preparation.fail(
        AppL10n.current.asrSecretKeyStateUnconfirmed,
        configError: true,
      );
    }
    return null;
  }

  Future<_Preparation> _doPrepare(int epoch) async {
    AsrEndpoint? localEndpoint;
    if (profilesEnabled) {
      final prepared = await _prepareProfileRuntime(epoch);
      if (prepared.outcome != null) return prepared.outcome!;
      localEndpoint = prepared.localEndpoint;
    }
    // A direct `start()`/`probe()` can run without a preceding `loadSettings`.
    // The in-memory flag alone would miss a marker left by an earlier process,
    // so read the durable record first. Its targetRef is kept for a later
    // clear retry even when the settings file already lost `apiKeyRef`.
    AsrSecretSaveRecord? journalRecord;
    try {
      journalRecord = await _saveJournal.read();
    } catch (_) {
      return _Preparation.fail(
        AppL10n.current.asrSecretKeyStateUnconfirmed,
        configError: true,
      );
    }
    if (journalRecord != null) {
      _saveJournalRecord = journalRecord;
      _secretSavePending = true;
      _apiKey = null;
      _apiKeyLoaded = false;
      return _Preparation.fail(
        AppL10n.current.asrSecretKeyStateUnconfirmed,
        configError: true,
      );
    }
    var blocked = _credentialsBlocked(epoch);
    if (blocked != null) return blocked;
    final endpoint = localEndpoint ?? _endpoint;
    if (endpoint == null) {
      return _Preparation.fail(
        AppL10n.current.asrHealthNotConfigured,
        configError: true,
      );
    }
    final keyError = await _ensureKey();
    if (keyError != null) {
      return _Preparation.fail(keyError, configError: true);
    }
    blocked = _credentialsBlocked(epoch);
    if (blocked != null) return blocked;
    final bearer = _apiKey;
    if (bearer != null && bearer.isNotEmpty && !isAsrKeyHeaderSafe(bearer)) {
      _apiKey = null;
      final l = AppL10n.current;
      _apiKeyError = l.asrSecretInvalidStoredKey;
      _log('[ASR] stored API Key rejected: invalid header characters');
      return _Preparation.fail(l.asrSecretInvalidStoredKey, configError: true);
    }
    final timeout = _settings.timeout;
    _transportNote = null;
    final localEngineToken = _activeLocalEngineToken();
    if (localEndpoint != null && localEngineToken == null) {
      return _Preparation.fail(
        _renderAsrErrorKey(AsrErrorKeys.localEngineUnavailable),
      );
    }

    if (_settings.protocol == AsrApiProtocol.inference) {
      // Native protocol: `/health` is the only probe. A 2xx answer is enough
      // to select batch transport; `/v1/models` is never queried and no
      // WebSocket handshake is attempted regardless of [AsrMode].
      blocked = _credentialsBlocked(epoch);
      if (blocked != null) return blocked;
      AsrHttpResult? nativeHealth;
      String? nativeHealthFailure;
      try {
        if (localEngineToken != null) {
          nativeHealth = await _httpClient.send(
            AsrBatchRequest(
              method: 'GET',
              uri: endpoint.healthUri,
              headers: <String, String>{
                AsrLocalEngineOptions.tokenHeader: localEngineToken,
              },
              bodyBytes: Uint8List(0),
            ),
            timeout: timeout,
          );
        } else {
          nativeHealth = await _httpClient.get(
            endpoint.healthUri,
            bearer: bearer,
            timeout: timeout,
          );
        }
      } on AsrTransportException catch (error) {
        nativeHealthFailure = redactAsrSecretText(
          error.message,
          secret: bearer,
          secrets: localEngineToken == null
              ? const <String>[]
              : <String>[localEngineToken],
        );
      }
      _Transport selected;
      if (nativeHealth != null && nativeHealth.isSuccess) {
        selected = _selectTransport(healthy: true);
      } else if (nativeHealth != null &&
          _isAuthStatus(nativeHealth.statusCode)) {
        return _Preparation.fail(
          AppL10n.current.asrHealthAuthFailedHttp(nativeHealth.statusCode),
          configError: true,
        );
      } else {
        final l = AppL10n.current;
        final reason = nativeHealthFailure != null
            ? '/health: $nativeHealthFailure'
            : '/health: HTTP ${nativeHealth?.statusCode ?? l.asrHealthNoResponse}';
        return _Preparation.fail(l.asrHealthUnavailableWithReason(reason));
      }
      if (selected == _Transport.batch) {
        _transportNote ??= _batchTransportNote;
      }
      blocked = _credentialsBlocked(epoch);
      if (blocked != null) return blocked;
      _transport = selected;
      _transportPrepared = true;
      return const _Preparation.ok();
    }

    AsrHttpResult? health;
    String? healthFailure;
    blocked = _credentialsBlocked(epoch);
    if (blocked != null) return blocked;
    try {
      health = await _httpClient.get(
        endpoint.healthUri,
        bearer: bearer,
        timeout: timeout,
      );
    } on AsrTransportException catch (error) {
      healthFailure = redactAsrSecretText(error.message, secret: bearer);
    }

    _Transport selected;
    if (health != null && health.isSuccess) {
      // `/health` is unauthenticated on many self-hosted servers.
      // Confirm the credential against `/v1/models` so a wrong/missing key
      // greys the switch out at probe time instead of failing at the first
      // take. A missing /v1/models is not fatal: /health already proved the
      // service is reachable.
      blocked = _credentialsBlocked(epoch);
      if (blocked != null) return blocked;
      try {
        final authModels = await _httpClient.get(
          endpoint.modelsUri,
          bearer: bearer,
          timeout: timeout,
        );
        if (_isAuthStatus(authModels.statusCode)) {
          return _Preparation.fail(
            AppL10n.current.asrHealthAuthFailedHttp(authModels.statusCode),
            configError: true,
          );
        }
      } on AsrTransportException {
        // Ignore: reachability is already established.
      }
      selected = _selectTransport(healthy: true);
    } else if (health != null && _isAuthStatus(health.statusCode)) {
      return _Preparation.fail(
        AppL10n.current.asrHealthAuthFailedHttp(health.statusCode),
        configError: true,
      );
    } else {
      AsrHttpResult? models;
      String? modelsFailure;
      blocked = _credentialsBlocked(epoch);
      if (blocked != null) return blocked;
      try {
        models = await _httpClient.get(
          endpoint.modelsUri,
          bearer: bearer,
          timeout: timeout,
        );
      } on AsrTransportException catch (error) {
        modelsFailure = redactAsrSecretText(error.message, secret: bearer);
      }
      if (models != null && models.isSuccess) {
        selected = _selectTransport(healthy: false);
      } else if (models != null && _isAuthStatus(models.statusCode)) {
        return _Preparation.fail(
          AppL10n.current.asrHealthAuthFailedHttp(models.statusCode),
          configError: true,
        );
      } else {
        final l = AppL10n.current;
        final reasons = <String>[];
        if (healthFailure != null) {
          reasons.add('/health: $healthFailure');
        } else if (health != null) {
          reasons.add('/health: HTTP ${health.statusCode}');
        }
        if (modelsFailure != null) {
          reasons.add('/v1/models: $modelsFailure');
        } else if (models != null) {
          reasons.add('/v1/models: HTTP ${models.statusCode}');
        }
        final reason = reasons.fold<String>(
          '',
          (joined, part) =>
              joined.isEmpty ? part : l.asrHealthReasonsJoin(joined, part),
        );
        return _Preparation.fail(
          l.asrHealthUnavailableWithReason(
            reason.isEmpty ? l.asrHealthNoResponse : reason,
          ),
        );
      }
    }

    // Verify the transport that will actually be used before declaring the
    // service ready. HTTP reachability alone cannot prove that `/v1/stream`
    // upgrades; the probe requires a real 101 handshake.
    if (selected == _Transport.stream) {
      if (_sessions.isNotEmpty) {
        // Never race a live take with a second connection; say so instead of
        // silently claiming the stream works.
        _transportNote = (
          kind: _TransportNoteKind.streamProbeSkipped,
          statusCode: 0,
          detail: '',
        );
      } else {
        blocked = _credentialsBlocked(epoch);
        if (blocked != null) return blocked;
        try {
          await _streamProbe(
            endpoint.streamUri(
              model: _settings.model,
              language: _settings.language,
            ),
            bearer: bearer,
            timeout: _wsProbeTimeout,
          );
        } on AsrTransportException catch (error) {
          if (error.isAuth) {
            // A definite WebSocket auth failure must not silently downgrade:
            // the same key would fail the batch path too.
            return _Preparation.fail(
              AppL10n.current.asrHealthWsAuthFailed(
                '${error.statusCode ?? '401/403'}',
              ),
            );
          }
          final fallback = _streamProbeFallback(
            error,
            redactAsrSecretText(error.message, secret: bearer),
          );
          if (fallback != null) return fallback;
          selected = _Transport.batch;
        } catch (error) {
          final fallback = _streamProbeFallback(
            null,
            redactAsrSecretText('$error', secret: bearer),
          );
          if (fallback != null) return fallback;
          selected = _Transport.batch;
        }
      }
    }
    if (selected == _Transport.batch) {
      _transportNote ??= _batchTransportNote;
    }
    // The save may have landed while the last request was in flight; never
    // publish a storable transport decision for stale credentials.
    blocked = _credentialsBlocked(epoch);
    if (blocked != null) return blocked;
    _transport = selected;
    _transportPrepared = true;
    return const _Preparation.ok();
  }

  static bool _isAuthStatus(int statusCode) =>
      statusCode == 401 || statusCode == 403;

  Future<String?> _ensureKey() async {
    if (profilesEnabled && _profilesLoaded) {
      return _ensureProfileKey();
    }
    if (_secretSavePending) {
      // Never read whatever is in the backend while a save is unresolved: the
      // settings file may already name a different endpoint/ref.
      return AppL10n.current.asrSecretKeyStateUnconfirmed;
    }
    if (_apiKeyLoaded) {
      final cached = _apiKey;
      if (cached != null && cached.isNotEmpty && !isAsrKeyHeaderSafe(cached)) {
        _apiKey = null;
        _apiKeyError = AppL10n.current.asrSecretInvalidStoredKey;
        _log('[ASR] stored API Key rejected: invalid header characters');
      }
      return _apiKeyError;
    }
    final ref = _settings.apiKeyRef;
    if (ref == null || ref.isEmpty) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = null;
      return null;
    }
    if (backendForSecretRef(ref) == null) {
      // Legacy/unknown storage: never fall back to reading plaintext settings.
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = AppL10n.current.asrSecretUnsupportedBackendSettings(ref);
      return _apiKeyError;
    }
    final store = await _storeForRef(ref);
    final key = await store.read();
    if (key == null || key.trim().isEmpty) {
      _apiKey = null;
      _apiKeyLoaded = true;
      // Probe for the actionable reason (e.g. Keychain -34018) and cache it.
      // Without the cache, the next prepare would skip the read and continue
      // with a null key (fail-open).
      final probe = await store.probe();
      final l = AppL10n.current;
      if (store.backend == AsrSecretBackend.memory) {
        _apiKeyError = l.asrSecretUnavailableMemory(store.backend.label);
      } else if (!probe.available) {
        _apiKeyError = l.asrSecretUnavailableWithReason(
          store.backend.label,
          _probeReason(probe),
        );
      } else {
        _apiKeyError = l.asrSecretUnavailable(store.backend.label);
      }
      return _apiKeyError;
    }
    final trimmed = key.trim();
    if (!isAsrKeyHeaderSafe(trimmed)) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = AppL10n.current.asrSecretInvalidStoredKey;
      _log('[ASR] stored API Key rejected: invalid header characters');
      return _apiKeyError;
    }
    _apiKey = trimmed;
    _apiKeyLoaded = true;
    _apiKeyError = null;
    _rememberSecrets(<String>[trimmed]);
    return null;
  }

  static String _probeReason(AsrSecretProbe probe) {
    final l = AppL10n.current;
    final reason = (probe.reason ?? '').trim();
    final status = probe.status;
    if (status == null) {
      return reason.isEmpty ? l.asrSecretProbeUnavailable : reason;
    }
    if (reason.contains('$status')) return reason;
    return reason.isEmpty
        ? 'OSStatus $status'
        : l.asrSecretProbeReasonWithStatus(reason, status);
  }
}
