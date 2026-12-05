// Public named parameters stay readable while the fields stay private, so
// initializing formals (`this._field`) cannot be used for this constructor.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../state/asr_secret_save_journal.dart';
import '../state/asr_settings_store.dart';
import 'app_paths.dart';
import 'asr_config.dart';
import 'asr_secret_store.dart';
import 'asr_transport.dart';

/// One parsed ASR event.
///
/// The shape is unchanged from the previous process-based implementation so the
/// controller's take-token gates, partial throttling and TranscriptStore
/// binding keep working without modification.
class AsrEvent {
  const AsrEvent({
    required this.type,
    required this.takeToken,
    this.fileId,
    this.text,
    this.gaps,
    this.code,
  });

  final String type; // partial | final | error
  final int takeToken;
  final int? fileId;
  final String? text;
  final int? gaps;
  final String? code;

  bool get isPartial => type == 'partial';
  bool get isFinal => type == 'final';
  bool get isError => type == 'error';
}

/// Observable availability of the configured ASR service (fail-closed).
@immutable
class AsrAvailability {
  const AsrAvailability.ok() : available = true, reason = null;

  const AsrAvailability.unavailable(this.reason) : available = false;

  final bool available;
  final String? reason;
}

/// External health, kept at six values so the controller's session-lost edge
/// and the settings switch keep their existing semantics.
enum AsrServiceHealth {
  /// No settings/probe has run yet this process.
  unknown,

  /// Not configured, invalid URL, missing key, or the service is unreachable.
  /// The switch is greyed out with [AsrService.healthDetail] as the reason.
  unavailable,

  /// Connecting/probing the service.
  starting,

  /// Service reachable and the current take session is healthy.
  ready,

  /// An active session was lost (reconnect exhausted) or authentication
  /// failed. This is the session-lost signal: partials are cleared and finals
  /// abandoned. Recording is never affected.
  failed,

  /// Explicitly stopped (setting off / shutdown) or configured but idle.
  stopped,
}

/// Result of saving service settings from the settings page.
@immutable
class AsrSettingsApplyResult {
  const AsrSettingsApplyResult({
    required this.ok,
    required this.message,
    required this.settings,
    this.backend,
  });

  final bool ok;
  final String message;
  final AsrSettings settings;
  final AsrSecretBackend? backend;
}

/// A pure client for a user-configured OpenAI-compatible ASR service.
///
/// The App no longer spawns a child process or looks for a local runtime
/// tree: it connects to the service over HTTP/WebSocket, forwards the decoded
/// 48 kHz PCM16 mono stream that [PcmTap] already broadcasts on
/// 127.0.0.1:17890, and maps server messages back onto [AsrEvent].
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
    required Duration connectTimeout,
    required Duration keychainProbeTimeout,
    required AsrStreamProbe streamProbe,
    required Duration wsProbeTimeout,
    required AsrSecretSaveJournal saveJournal,
    MethodChannel? keychainChannel,
    FileAsrSecretStore? fileStore,
    required void Function(String message)? logSink,
  }) : _settingsLoader = settingsLoader,
       _settingsSaver = settingsSaver,
       _secretStoreOverride = secretStore,
       _httpClient = httpClient ?? AsrHttpClient(),
       _ownsHttpClient = httpClient == null,
       _pcmPort = pcmPort,
       _tailDrain = tailDrain,
       _finalTimeout = finalTimeout,
       _connectTimeout = connectTimeout,
       _keychainProbeTimeout = keychainProbeTimeout,
       _streamProbe = streamProbe,
       _wsProbeTimeout = wsProbeTimeout,
       _saveJournal = saveJournal,
       _keychainChannel = keychainChannel,
       _fileStore = fileStore,
       _logSink = logSink;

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
    connectTimeout: const Duration(seconds: 2),
    keychainProbeTimeout: const Duration(seconds: 3),
    // 5 s budget for the WebSocket probe. Each connect stage is capped; the
    // probe never sends `{type:start}` and closes immediately.
    streamProbe: probeAsrWebSocket,
    wsProbeTimeout: const Duration(seconds: 5),
    saveJournal: const AsrSecretSaveJournal(),
    logSink: null,
  );

  /// Test seam: no process, no real settings file, no Keychain. Fake
  /// subclasses call `super.forTesting()`; unit tests can inject HTTP/WS
  /// endpoints by pointing [AsrSettings.baseUrl] at a local fake server.
  ///
  /// The WebSocket probe defaults to a no-op so transport-level tests keep
  /// their exact session counts; tests that exercise A6 must pass
  /// [probeAsrWebSocket] explicitly. [secretStore] keeps its meaning as an
  /// explicit store override (it wins over the ref-routed backend); when
  /// omitted, reads/writes follow `apiKeyRef`.
  @visibleForTesting
  AsrService.forTesting({
    AsrSettingsLoader? settingsLoader,
    AsrSettingsSaver? settingsSaver,
    AsrSecretStore? secretStore,
    AsrHttpClient? httpClient,
    int pcmPort = 17890,
    Duration tailDrain = Duration.zero,
    Duration finalTimeout = const Duration(seconds: 5),
    Duration connectTimeout = const Duration(seconds: 2),
    Duration keychainProbeTimeout = const Duration(seconds: 3),
    AsrStreamProbe? streamProbe,
    Duration wsProbeTimeout = const Duration(seconds: 5),
    AsrSecretSaveJournal? saveJournal,
    MethodChannel? keychainChannel,
    FileAsrSecretStore? fileStore,
    void Function(String message)? logSink,
  }) : this._(
         settingsLoader: settingsLoader ?? _defaultTestSettingsLoader,
         settingsSaver: settingsSaver ?? _noopSettingsSaver,
         secretStore: secretStore,
         httpClient: httpClient,
         pcmPort: pcmPort,
         tailDrain: tailDrain,
         finalTimeout: finalTimeout,
         connectTimeout: connectTimeout,
         keychainProbeTimeout: keychainProbeTimeout,
         streamProbe: streamProbe ?? _noopStreamProbe,
         wsProbeTimeout: wsProbeTimeout,
         saveJournal: saveJournal ?? const AsrSecretSaveJournal(),
         keychainChannel: keychainChannel,
         fileStore: fileStore,
         logSink: logSink ?? _noopLog,
       );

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
  final Duration _connectTimeout;
  final Duration _keychainProbeTimeout;
  final AsrStreamProbe _streamProbe;
  final Duration _wsProbeTimeout;
  final MethodChannel? _keychainChannel;
  final FileAsrSecretStore? _fileStore;
  final MemoryAsrSecretStore _memoryStore = MemoryAsrSecretStore();
  final void Function(String message)? _logSink;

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

  AsrSettings _settings = const AsrSettings();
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

  /// Bumped when [applySettings] starts, around the key backend operation, and
  /// around every settings commit (URL-only saves included). An in-flight
  /// prepare compares it before each request and before publishing its
  /// transport decision, so credentials/transport verified for the old
  /// configuration are never used for the new one.
  int _credentialsEpoch = 0;

  static const String _keyStateUnconfirmed = 'API Key 状态待确认，请重新保存设置';
  static const String _pendingSaveRequiresKey =
      '上次 ASR 保存未完成，请重新填写 API Key 或清除后重试';
  static const String _keySaveUnconfirmed = 'API Key 保存状态待确认，请重试';
  static const String _journalClearFailed = '配置已保存，但保存状态未清理，请重试';
  static const String _pendingClearTargetUnknown = '无法确认要清除的密钥后端，请重新填写 API Key';

  _Transport _transport = _Transport.none;
  bool _transportPrepared = false;
  Future<_Preparation>? _preparing;
  bool _autoDowngradeToBatch = false;
  String? _transportNote;

  bool _started = false;
  bool _shuttingDown = false;
  Future<void>? _stopping;

  final Map<int, _TakeSession> _sessions = <int, _TakeSession>{};
  final Map<int, int?> _fileIds = <int, int?>{};
  final List<_PendingTake> _pending = <_PendingTake>[];

  /// Inside the app sandbox this lands in
  /// ~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/
  final File _logFile = File(AppPaths.logsPath('soundcore-asr.log'));

  File get logFile => _logFile;

  /// Last loaded/applied configuration (never contains the API key).
  AsrSettings get settings => _settings;

  /// Backend currently holding the key, once resolved. Null before the first
  /// probe/save in this process.
  AsrSecretBackend? get secretBackend => _secretStore?.backend;

  void _log(String message) {
    final sink = _logSink;
    if (sink != null) {
      sink(message);
      return;
    }
    debugPrint(message);
    try {
      _logFile.parent.createSync(recursive: true);
      if (_logFile.existsSync() && _logFile.lengthSync() > 1024 * 1024) {
        _logFile.writeAsStringSync('');
      }
      _logFile.writeAsStringSync(
        '${DateTime.now().toIso8601String()} $message\n',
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
  Future<AsrSettings> loadSettings() async {
    AsrSettings loaded;
    try {
      loaded = await _settingsLoader();
    } catch (error) {
      _log('[ASR] settings load failed: $error');
      loaded = const AsrSettings();
    }
    final changed = loaded != _settings;
    _settings = loaded;
    _endpoint = AsrEndpoint.tryParse(loaded.baseUrl);
    if (changed) {
      // The persisted ref may now point at a different backend (or none). A
      // cached plaintext key from the previous configuration must not be
      // handed to a later take before `_ensureKey` re-reads the new ref.
      _apiKey = null;
      _apiKeyLoaded = false;
      _apiKeyError = null;
      _transportPrepared = false;
      _transport = _Transport.none;
      _autoDowngradeToBatch = false;
      _transportNote = null;
    }
    final wasPending = _secretSavePending;
    final journalRecord = await _saveJournal.read();
    _saveJournalRecord = journalRecord;
    _secretSavePending = journalRecord != null;
    if (_secretSavePending) {
      // A save is unresolved. Never keep a credential that the persisted
      // settings may no longer describe; the next save must supply it again.
      _apiKey = null;
      _apiKeyLoaded = false;
      _apiKeyError = null;
    }
    if (_secretSavePending && !wasPending) {
      _log(
        '[ASR] pending secret-save marker found; preparation stays blocked '
        'until settings are saved again with a key operation',
      );
    }
    if (!_started && !_shuttingDown) _applyConfiguredHealth();
    return loaded;
  }

  /// Persists the master switch without touching a running session.
  ///
  /// Called by the settings toggle after [probe]/[start]/[stop]; keeping the
  /// write here avoids re-reading and rewriting the whole file from the
  /// controller and keeps the in-memory snapshot in sync.
  Future<void> setEnabled(bool enabled) async {
    final next = _settings.copyWith(enabled: enabled && _settings.hasBaseUrl);
    if (next == _settings) return;
    _settings = next;
    try {
      await _settingsSaver(next);
    } catch (error) {
      _log('[ASR] enabled save failed: $error');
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
  Future<AsrSettingsApplyResult> applySettings(
    AsrSettings candidate, {
    String? apiKey,
    bool clearKey = false,
  }) async {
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
        message: '服务地址无效：仅支持 http/https/ws/wss，且不能包含账号、查询参数或片段',
        settings: _settings,
        backend: _secretStore?.backend,
      );
    }
    next = next.copyWith(baseUrl: normalizedAsrBaseUrl(next.baseUrl) ?? '');
    // An empty URL means "not configured": never persist enabled=true without
    // a service to talk to.
    next = next.copyWith(enabled: next.enabled && next.hasBaseUrl);

    final newKey = apiKey?.trim() ?? '';
    final hasNewKey = newKey.isNotEmpty;
    final keyOp = hasNewKey || clearKey;

    // A marker left by an earlier attempt means the settings file and the key
    // backend may disagree. The record (not just its existence) is needed:
    // after a failed clear the settings file already says `apiKeyRef: null`,
    // so a retry after `loadSettings` can only learn the old backend from here.
    final readRecord = await _saveJournal.read();
    if (readRecord != null) _saveJournalRecord = readRecord;
    final pendingRecord =
        readRecord ?? (_secretSavePending ? _saveJournalRecord : null);
    final hadPending = _secretSavePending || readRecord != null;
    if (hadPending) _secretSavePending = true;
    if (hadPending && !keyOp) {
      return AsrSettingsApplyResult(
        ok: false,
        message: _pendingSaveRequiresKey,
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
          message: '不支持的 API Key 存储（$ref）；请重新填写 API Key',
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
          message: _pendingClearTargetUnknown,
          settings: _settings,
          backend: _secretStore?.backend,
        );
      }
      if (ref != null && ref.isNotEmpty && backendForSecretRef(ref) == null) {
        return AsrSettingsApplyResult(
          ok: false,
          message: '不支持的 API Key 存储（$ref）；无法清除，请重新填写 API Key',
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
          message: '无法记录 API Key 保存状态，配置未保存；请重试',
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
      _log(
        '[ASR] settings save failed'
        '${keyStore == null ? "" : " (key target ${keyStore.backend.wireName})"}: '
        '$error',
      );
      final String message;
      if (hadPending) {
        message = '配置保存失败：$error；$_pendingSaveRequiresKey';
      } else if (journalCleared) {
        message = '配置保存失败：$error，请重试';
      } else {
        message = '配置保存失败：$error；保存状态未能清理，请重试';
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
          message: _keySaveUnconfirmed,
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
          message: _keySaveUnconfirmed,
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
    _endpoint = AsrEndpoint.tryParse(next.baseUrl);
    _transportPrepared = false;
    _transport = _Transport.none;
    _autoDowngradeToBatch = false;
    _transportNote = null;
    if (keyStore != null) {
      _secretStore = keyStore;
      _secretStoreRef = keyStore.backend.wireName;
    }
    if (keyWritten) {
      _apiKey = newKey;
      _apiKeyLoaded = true;
      _apiKeyError = null;
    } else if (keyCleared) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = null;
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
          message: _journalClearFailed,
          settings: next,
          backend: _secretStore?.backend,
        );
      }
      _secretSavePending = false;
      _saveJournalRecord = null;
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
        AsrSecretBackend.file =>
          '已保存。Keychain 不可用，API Key 已保存到 App 容器内的 0600 文件'
              '（仅当前用户可读），重启后无需重新填写。',
        AsrSecretBackend.memory =>
          '已保存。Keychain 与容器文件均不可用，API Key 仅保存在本次运行内存，重启后需重新填写。',
        AsrSecretBackend.keychain => '已保存，API Key 已存入 Keychain。',
      };
    } else if (keyCleared) {
      message = '已保存，已清除 API Key（${keyStore?.backend.label ?? "密钥后端"}）。';
    } else {
      message = next.hasBaseUrl ? '已保存。' : '已保存；填写服务地址后即可开启在线转写。';
    }
    return AsrSettingsApplyResult(
      ok: true,
      message: message,
      settings: next,
      backend: backend,
    );
  }

  /// Probes the service (HTTP `/health`, falling back to `/v1/models`) and
  /// updates health. Never spawns anything and never blocks recording.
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
      final endpoint = _endpoint;
      if (endpoint == null) {
        final reason = _settings.baseUrl.trim().isEmpty
            ? '未配置 ASR 服务地址'
            : 'ASR 服务地址无效（仅支持 http/https/ws/wss）';
        _setHealth(AsrServiceHealth.unavailable);
        _setDetail(reason);
        return AsrAvailability.unavailable(reason);
      }
      _setHealth(AsrServiceHealth.starting);
      _setDetail('正在检查 ASR 服务…');
      final prepared = await _prepareTransport(force: true);
      if (!prepared.ok) {
        final failed = !prepared.configError;
        _setHealth(
          failed ? AsrServiceHealth.failed : AsrServiceHealth.unavailable,
        );
        _setDetail(prepared.reason);
        if (failed) _emitServiceError('probe_failed');
        return AsrAvailability.unavailable(prepared.reason);
      }
      _setHealth(_started ? AsrServiceHealth.ready : AsrServiceHealth.stopped);
      _setDetail(_withTransportNote('ASR 服务可用（${_transportLabel()}）'));
      return const AsrAvailability.ok();
    } catch (error) {
      final reason = 'ASR 服务检查失败：$error';
      _log('[ASR] probe failed: $error');
      _setHealth(AsrServiceHealth.failed);
      _setDetail(reason);
      _emitServiceError('probe_failed');
      return AsrAvailability.unavailable(reason);
    }
  }

  // ── Lifecycle ────────────────────────────────────────────────────────

  /// Starts the client. Idempotent; a second call while running is a no-op.
  void start() {
    if (_shuttingDown || _started) return;
    _started = true;
    _setHealth(AsrServiceHealth.starting);
    _setDetail('正在连接 ASR 服务…');
    unawaited(_startInternal());
  }

  Future<void> _startInternal() async {
    try {
      // Reuse the transport decision probe() just made; a forced re-prepare
      // here would open a second WebSocket on every enable.
      final prepared = await _prepareTransport();
      if (!_started || _shuttingDown) return;
      if (!prepared.ok) {
        final failed = !prepared.configError;
        _setHealth(
          failed ? AsrServiceHealth.failed : AsrServiceHealth.unavailable,
        );
        _setDetail(prepared.reason);
        if (failed) _emitServiceError('start_failed');
        return;
      }
      _setHealth(AsrServiceHealth.ready);
      _setDetail(_withTransportNote('ASR 服务已就绪（${_transportLabel()}）'));
      _flushPendingTakes();
    } catch (error) {
      if (!_started || _shuttingDown) return;
      _log('[ASR] start failed: $error');
      _setHealth(AsrServiceHealth.failed);
      _setDetail('ASR 服务连接失败：$error');
      _emitServiceError('start_failed');
    }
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

  Future<void> _stop(Duration grace) async {
    _shuttingDown = true;
    _started = false;
    _pending.clear();
    final sessions = _sessions.values.toList(growable: false);
    _sessions.clear();
    _fileIds.clear();
    try {
      await Future.wait(sessions.map((session) => session.abort()))
          .timeout(grace);
    } catch (_) {
      // Shutdown must not wait forever on a dead socket.
    }
    _transportPrepared = false;
    _transport = _Transport.none;
    if (_endpoint == null) {
      _setHealth(AsrServiceHealth.unavailable);
      _setDetail(
        _settings.baseUrl.trim().isEmpty
            ? '未配置 ASR 服务地址'
            : 'ASR 服务地址无效（仅支持 http/https/ws/wss）',
      );
    } else {
      _setHealth(AsrServiceHealth.stopped);
      _setDetail('在线转写已停止');
    }
    _shuttingDown = false;
  }

  Future<void> _restartForNewSettings() async {
    final sessions = _sessions.values.toList(growable: false);
    _sessions.clear();
    _fileIds.clear();
    _pending.clear();
    try {
      await Future.wait(sessions.map((session) => session.abort()))
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
    _transportPrepared = false;
    _transport = _Transport.none;
    if (!_settings.enabled || _endpoint == null) {
      _started = false;
      _applyConfiguredHealth();
      return;
    }
    _started = true;
    _setHealth(AsrServiceHealth.starting);
    _setDetail('配置已更新，正在重新连接 ASR 服务…');
    unawaited(_startInternal());
  }

  /// Closes the HTTP client and event stream. Used by tests; production keeps
  /// the singleton for the app lifetime.
  @visibleForTesting
  Future<void> dispose() async {
    await stop();
    if (_ownsHttpClient) _httpClient.close();
    await _events.close();
    _health.dispose();
    _healthDetail.dispose();
  }

  // ── Take protocol ────────────────────────────────────────────────────

  /// Opens a session for one App take. If the service is still connecting the
  /// request is queued until [AsrServiceHealth.ready]; a new take never
  /// re-sends an old take's audio.
  void startTake(int takeToken, {int? fileId}) {
    if (!_started || _shuttingDown || takeToken <= 0) return;
    // A pending secret save means the persisted settings may name a backend
    // that was never written/cleared. Never open a take (and never reuse the
    // cached key) until a save with a key operation resolves the marker.
    if (_secretSavePending) return;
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
        _setDetail('流式会话已中断，后续录音改用批量模式');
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

  void _flushPendingTakes() {
    if (!_started || _health.value != AsrServiceHealth.ready) return;
    if (_pending.isEmpty) return;
    final queued = _pending.toList(growable: false);
    _pending.clear();
    for (final item in queued) {
      _beginTake(item.token);
    }
  }

  void _beginTake(int takeToken) {
    if (!_started || _shuttingDown) return;
    // Also checked here because queued takes are flushed from session/probe
    // callbacks that can race a settings save failure.
    if (_secretSavePending) return;
    if (_sessions.containsKey(takeToken)) return;
    final endpoint = _endpoint;
    if (endpoint == null || _transport == _Transport.none) return;
    final session = _TakeSession(
      service: this,
      token: takeToken,
      fileId: _fileIds[takeToken],
      mode: _transport,
      endpoint: endpoint,
      apiKey: _apiKey,
      settings: _settings,
      pcmPort: _pcmPort,
      tailDrain: _tailDrain,
      finalTimeout: _finalTimeout,
      connectTimeout: _connectTimeout,
      log: _log,
    );
    _sessions[takeToken] = session;
    unawaited(session.start());
  }

  void _onSessionDone(int takeToken) {
    _sessions.remove(takeToken);
    _fileIds.remove(takeToken);
  }

  // ── Preparation / health ─────────────────────────────────────────────

  Future<_Preparation> _prepareTransport({bool force = false}) {
    // Checked before any cache hit: an unresolved secret save (persisted or
    // in-memory) must never be served from a previously prepared transport.
    if (_secretSavePending) {
      return Future<_Preparation>.value(
        const _Preparation.fail(_keyStateUnconfirmed, configError: true),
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
      return const _Preparation.fail(_keyStateUnconfirmed, configError: true);
    }
    if (epoch != _credentialsEpoch) {
      return const _Preparation.fail(_keyStateUnconfirmed, configError: true);
    }
    return null;
  }

  Future<_Preparation> _doPrepare(int epoch) async {
    // A direct `start()`/`probe()` can run without a preceding `loadSettings`.
    // The in-memory flag alone would miss a marker left by an earlier process,
    // so read the durable record first. Its targetRef is kept for a later
    // clear retry even when the settings file already lost `apiKeyRef`.
    AsrSecretSaveRecord? journalRecord;
    try {
      journalRecord = await _saveJournal.read();
    } catch (_) {
      return const _Preparation.fail(_keyStateUnconfirmed, configError: true);
    }
    if (journalRecord != null) {
      _saveJournalRecord = journalRecord;
      _secretSavePending = true;
      _apiKey = null;
      _apiKeyLoaded = false;
      return const _Preparation.fail(_keyStateUnconfirmed, configError: true);
    }
    var blocked = _credentialsBlocked(epoch);
    if (blocked != null) return blocked;
    final endpoint = _endpoint;
    if (endpoint == null) {
      return const _Preparation.fail('未配置 ASR 服务地址', configError: true);
    }
    final keyError = await _ensureKey();
    if (keyError != null) {
      return _Preparation.fail(keyError, configError: true);
    }
    blocked = _credentialsBlocked(epoch);
    if (blocked != null) return blocked;
    final bearer = _apiKey;
    final timeout = _settings.timeout;
    _transportNote = null;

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
      healthFailure = error.message;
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
            'ASR 服务鉴权失败（HTTP ${authModels.statusCode}）',
            configError: true,
          );
        }
      } on AsrTransportException {
        // Ignore: reachability is already established.
      }
      selected = _selectTransport(healthy: true);
    } else if (health != null && _isAuthStatus(health.statusCode)) {
      return _Preparation.fail(
        'ASR 服务鉴权失败（HTTP ${health.statusCode}）',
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
        modelsFailure = error.message;
      }
      if (models != null && models.isSuccess) {
        selected = _selectTransport(healthy: false);
      } else if (models != null && _isAuthStatus(models.statusCode)) {
        return _Preparation.fail(
          'ASR 服务鉴权失败（HTTP ${models.statusCode}）',
          configError: true,
        );
      } else {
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
        return _Preparation.fail(
          'ASR 服务不可用（${reasons.isEmpty ? "无响应" : reasons.join("；")}）',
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
        _transportNote = '录音进行中，跳过 WebSocket 探测；流式传输未验证';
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
              'ASR WebSocket 鉴权失败（HTTP ${error.statusCode ?? "401/403"}）；'
              '请检查 API Key 或改用批量模式',
            );
          }
          final fallback = _streamProbeFallback(error.message);
          if (fallback != null) return fallback;
          selected = _Transport.batch;
        } catch (error) {
          final fallback = _streamProbeFallback('$error');
          if (fallback != null) return fallback;
          selected = _Transport.batch;
        }
      }
    }
    if (selected == _Transport.batch) {
      _transportNote ??= '批量模式仅验证连通/鉴权，未验证上传转写';
    }
    // The save may have landed while the last request was in flight; never
    // publish a storable transport decision for stale credentials.
    blocked = _credentialsBlocked(epoch);
    if (blocked != null) return blocked;
    _transport = selected;
    _transportPrepared = true;
    return const _Preparation.ok();
  }

  /// Auto mode may fall back to batch on a non-auth WebSocket failure; stream
  /// mode must fail closed. Returns null when the caller should switch to
  /// batch.
  _Preparation? _streamProbeFallback(String message) {
    if (_settings.mode == AsrMode.auto) {
      _autoDowngradeToBatch = true;
      _transportNote = '流式不可用（$message），已降级为批量；批量上传转写尚未验证';
      return null;
    }
    return _Preparation.fail('ASR WebSocket 握手失败：$message；服务可能只提供批量接口，请改用批量模式');
  }

  _Transport _selectTransport({required bool healthy}) {
    if (_settings.mode == AsrMode.batch) return _Transport.batch;
    if (_settings.mode == AsrMode.stream) return _Transport.stream;
    if (_autoDowngradeToBatch) return _Transport.batch;
    return healthy ? _Transport.stream : _Transport.batch;
  }

  static bool _isAuthStatus(int statusCode) =>
      statusCode == 401 || statusCode == 403;

  Future<String?> _ensureKey() async {
    if (_secretSavePending) {
      // Never read whatever is in the backend while a save is unresolved: the
      // settings file may already name a different endpoint/ref.
      return _keyStateUnconfirmed;
    }
    if (_apiKeyLoaded) return _apiKeyError;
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
      _apiKeyError = '不支持的 API Key 存储（$ref）；请在设置中重新填写';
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
      if (store.backend == AsrSecretBackend.memory) {
        _apiKeyError =
            'API Key 不可用（${store.backend.label}）：Key 只存在于进程内存，'
            '重启后已丢失；请在设置中重新填写';
      } else if (!probe.available) {
        _apiKeyError =
            'API Key 不可用（${store.backend.label}：${_probeReason(probe)}）；'
            '请在设置中重新填写';
      } else {
        _apiKeyError = 'API Key 不可用（${store.backend.label}）；请在设置中重新填写';
      }
      return _apiKeyError;
    }
    _apiKey = key.trim();
    _apiKeyLoaded = true;
    _apiKeyError = null;
    return null;
  }

  static String _probeReason(AsrSecretProbe probe) {
    final reason = (probe.reason ?? '').trim();
    final status = probe.status;
    if (status == null) return reason.isEmpty ? '不可用' : reason;
    if (reason.contains('$status')) return reason;
    return reason.isEmpty ? 'OSStatus $status' : '$reason（OSStatus $status）';
  }

  /// The store selected by `apiKeyRef`; an explicit test override always wins.
  Future<AsrSecretStore> _storeForRef(String ref) async {
    final override = _secretStoreOverride;
    if (override != null) return override;
    final cached = _secretStore;
    if (cached != null && _secretStoreRef == ref) return cached;
    final store = storeForSecretRef(
      ref,
      keychainChannel: _keychainChannel,
      probeTimeout: _keychainProbeTimeout,
      fileStore: _fileStore,
      memoryStore: _memoryStore,
    );
    if (store == null) {
      // _ensureKey validates refs before calling this; keep it fail-closed.
      throw StateError('unsupported apiKeyRef: $ref');
    }
    _secretStore = store;
    _secretStoreRef = ref;
    return store;
  }

  /// Store for writing a fresh key: the ref backend when usable, otherwise the
  /// Keychain → 0600 file → memory availability chain (the ref is then updated
  /// to the backend that actually accepted the key).
  Future<AsrSecretStore> _openStoreForWrite(String? ref) async {
    final override = _secretStoreOverride;
    if (override != null) return override;
    if (ref != null && ref.isNotEmpty) {
      final preferred = storeForSecretRef(
        ref,
        keychainChannel: _keychainChannel,
        probeTimeout: _keychainProbeTimeout,
        fileStore: _fileStore,
        memoryStore: _memoryStore,
      );
      if (preferred != null) {
        final probe = await preferred.probe();
        if (probe.available) return preferred;
        _log(
          '[ASR] apiKeyRef=$ref 后端不可用：${probe.reason ?? "unknown"}；'
          '改用可用性顺序保存',
        );
      }
    }
    return resolveAsrSecretStore(
      keychainChannel: _keychainChannel,
      probeTimeout: _keychainProbeTimeout,
      fileStore: _fileStore,
      memoryStore: _memoryStore,
      log: _log,
    );
  }

  /// Clears [store], using the optional result-reporting capability when the
  /// backend supports it. Best-effort stores keep their historical contract.
  Future<bool> _deleteSecret(AsrSecretStore store) async {
    if (store is AsrSecretStoreDeletion) {
      return (store as AsrSecretStoreDeletion).deleteWithResult();
    }
    await store.delete();
    return true;
  }

  /// Writes a key, turning an unexpected backend exception into "unconfirmed".
  ///
  /// A `false`/throw here may still mean the value reached the Keychain (the
  /// platform call can time out after `SecItemUpdate`), so callers must keep
  /// the journal and fail closed instead of guessing.
  Future<bool> _writeSecretSafe(AsrSecretStore store, String secret) async {
    try {
      return await store.write(secret);
    } catch (error) {
      _log('[ASR] key write failed (${store.backend.wireName}): $error');
      return false;
    }
  }

  /// Clears [store] with the same unconfirmed-means-false contract.
  Future<bool> _deleteSecretSafe(AsrSecretStore store) async {
    try {
      return await _deleteSecret(store);
    } catch (error) {
      _log('[ASR] key clear failed (${store.backend.wireName}): $error');
      return false;
    }
  }

  /// Store for clearing: exactly the override or the ref backend. A null ref
  /// (anonymous) means there is nothing this service owns to delete.
  Future<AsrSecretStore?> _openStoreForClear(String? ref) async {
    final override = _secretStoreOverride;
    if (override != null) return override;
    if (ref == null || ref.isEmpty) return null;
    return storeForSecretRef(
      ref,
      keychainChannel: _keychainChannel,
      probeTimeout: _keychainProbeTimeout,
      fileStore: _fileStore,
      memoryStore: _memoryStore,
    );
  }

  void _applyConfiguredHealth() {
    if (_started) return;
    if (_endpoint == null) {
      _setHealth(AsrServiceHealth.unavailable);
      _setDetail(
        _settings.baseUrl.trim().isEmpty
            ? '未配置 ASR 服务地址'
            : 'ASR 服务地址无效（仅支持 http/https/ws/wss）',
      );
    } else {
      _setHealth(AsrServiceHealth.stopped);
      _setDetail('未启用在线转写');
    }
  }

  String _transportLabel() {
    return switch (_transport) {
      _Transport.stream => '流式',
      _Transport.batch => '批量',
      _Transport.none => '未连接',
    };
  }

  /// Appends the preparation caveat (WS skipped/downgraded, batch upload not
  /// verified) so the settings page never overstates what was checked.
  String _withTransportNote(String base) {
    final note = _transportNote;
    return note == null || note.isEmpty ? base : '$base；$note';
  }

  /// The first successful batch upload proves the POST leg; drop the
  /// "upload not verified" caveat from subsequent status lines.
  void _onBatchUploadVerified() {
    _transportNote = null;
  }

  void _setHealth(AsrServiceHealth next) {
    if (_health.value == next) return;
    _health.value = next;
  }

  void _setDetail(String? detail) {
    if (_healthDetail.value == detail) return;
    _healthDetail.value = detail;
  }

  // ── Session callbacks (called from _TakeSession) ─────────────────────

  void _sessionReady(_TakeSession session) {
    if (!_started || _shuttingDown || session.isStopping) return;
    _setHealth(AsrServiceHealth.ready);
    _setDetail(_withTransportNote('ASR 服务已就绪（${session.transportLabel}）'));
    _flushPendingTakes();
  }

  void _sessionRecovering(_TakeSession session, String detail) {
    if (!_started || _shuttingDown || session.isStopping) return;
    // The external enum stays at six values; "recovering" is represented as
    // starting plus a detail line, so the controller never sees a failed edge
    // for a reconnect attempt.
    _setHealth(AsrServiceHealth.starting);
    _setDetail(detail);
  }

  void _sessionLost(_TakeSession session, String reason) {
    if (!_started || _shuttingDown) return;
    if (_settings.mode == AsrMode.auto) _autoDowngradeToBatch = true;
    _setHealth(AsrServiceHealth.failed);
    _setDetail(reason);
    _emitError(session, 'session_lost');
  }

  void _sessionAuthFailed(_TakeSession session, String reason) {
    if (!_started || _shuttingDown) return;
    _setHealth(AsrServiceHealth.failed);
    _setDetail(reason);
    _emitError(session, 'auth_failed');
  }

  void _sessionBatchFailed(_TakeSession session, String reason) {
    if (!_started || _shuttingDown || session.isStopping) return;
    _setHealth(AsrServiceHealth.failed);
    _setDetail(reason);
  }

  void _noteAutoDowngrade(String reason) {
    _autoDowngradeToBatch = true;
    _transport = _Transport.batch;
    _transportPrepared = true;
    _log('[ASR] auto: 流式握手失败，本 take 起降级为批量：$reason');
    if (!_started || _shuttingDown) return;
    _setHealth(AsrServiceHealth.ready);
    _setDetail('流式不可用，已降级为批量模式');
    _flushPendingTakes();
  }

  void _emitPartial(_TakeSession session, String text) {
    _emit(
      AsrEvent(
        type: 'partial',
        takeToken: session.token,
        fileId: session.fileId,
        text: text,
      ),
    );
  }

  void _emitFinal(_TakeSession session, String text) {
    _emit(
      AsrEvent(
        type: 'final',
        takeToken: session.token,
        fileId: session.fileId,
        text: text,
      ),
    );
  }

  void _emitError(_TakeSession session, String code) {
    _emit(
      AsrEvent(
        type: 'error',
        takeToken: session.token,
        fileId: session.fileId,
        code: code,
      ),
    );
  }

  /// Service-level failure without a live take session (probe/start). The
  /// controller ignores `takeToken: 0` for transcript gating but still records
  /// the error, so a failed probe is observable rather than silent.
  void _emitServiceError(String code) {
    _emit(AsrEvent(type: 'error', takeToken: 0, code: code));
  }

  void _emit(AsrEvent event) {
    if (_events.isClosed) return;
    _events.add(event);
  }
}

// ── Internal types ─────────────────────────────────────────────────────

typedef AsrSettingsLoader = Future<AsrSettings> Function();
typedef AsrSettingsSaver = Future<void> Function(AsrSettings settings);

enum _Transport { none, stream, batch }

class _Preparation {
  const _Preparation.ok() : ok = true, reason = '', configError = false;

  const _Preparation.fail(this.reason, {this.configError = false}) : ok = false;

  final bool ok;
  final String reason;
  final bool configError;
}

class _PendingTake {
  _PendingTake({required this.token, required this.fileId});

  final int token;
  int? fileId;
}

/// One WebSocket or batch session per App take.
///
/// Owns a fresh TCP connection to the PcmTap loopback port. The connection is
/// drained before `stop` is sent so the device's last buffered frames reach the
/// service; the session then waits for the server final (stream) or flushes the
/// remaining WAV chunk (batch), with a bounded local-final fallback.
class _TakeSession {
  _TakeSession({
    required this.service,
    required this.token,
    required this.fileId,
    required this.mode,
    required this.endpoint,
    required this.apiKey,
    required this.settings,
    required this.pcmPort,
    required this.tailDrain,
    required this.finalTimeout,
    required this.connectTimeout,
    required this.log,
  });

  final AsrService service;
  final int token;
  int? fileId;
  _Transport mode;
  final AsrEndpoint endpoint;
  final String? apiKey;
  final AsrSettings settings;
  final int pcmPort;
  final Duration tailDrain;
  final Duration finalTimeout;
  final Duration connectTimeout;
  final void Function(String message) log;

  bool _stopping = false;
  bool _finished = false;
  bool _aborted = false;
  Future<void>? _stopFuture;

  // Audio (PcmTap loopback).
  Socket? _audio;
  Timer? _audioReconnect;
  int _audioAttempts = 0;

  // Stream transport.
  AsrWebSocketConnection? _ws;
  StreamSubscription<Object?>? _wsSub;
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;
  static const int _maxReconnectAttempts = 3;
  final BytesBuilder _pendingStream = BytesBuilder(copy: false);
  static const int _maxStreamBufferBytes = 1024 * 1024;
  String _textPrefix = '';
  String _lastPartial = '';
  String? _finalText;
  bool _finalEmitted = false;
  Completer<String?>? _finalCompleter;

  // Batch transport.
  Timer? _chunkTimer;
  final BytesBuilder _batchBuffer = BytesBuilder(copy: false);
  final AsrDownsampler48to16 _downsampler = AsrDownsampler48to16();
  String _batchText = '';
  Future<void> _postChain = Future<void>.value();

  bool get isStopping => _stopping || _finished || _aborted;

  String get transportLabel => mode == _Transport.stream ? '流式' : '批量';

  Future<void> start() async {
    unawaited(_connectAudio());
    if (mode == _Transport.stream) {
      final connected = await _connectStream(initial: true);
      if (!connected && mode == _Transport.batch && !_finished) {
        _startBatch();
      }
      return;
    }
    _startBatch();
  }

  // ── PcmTap loopback ──────────────────────────────────────────────────

  Future<void> _connectAudio() async {
    if (_finished || _stopping) return;
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        pcmPort,
        timeout: connectTimeout,
      );
      if (_finished || _stopping) {
        socket.destroy();
        return;
      }
      socket.setOption(SocketOption.tcpNoDelay, true);
      _audio = socket;
      _audioAttempts = 0;
      socket.listen(
        _onAudioData,
        onError: (Object error) => _onAudioGone(error),
        onDone: () => _onAudioGone(null),
        cancelOnError: false,
      );
    } catch (error) {
      _audioAttempts++;
      if (_audioAttempts == 1) {
        log('[ASR] PcmTap 127.0.0.1:$pcmPort 暂不可用：$error');
      }
      _scheduleAudioReconnect();
    }
  }

  void _onAudioGone(Object? error) {
    try {
      _audio?.destroy();
    } catch (_) {}
    _audio = null;
    if (error != null) log('[ASR] PcmTap 读取中断：$error');
    _scheduleAudioReconnect();
  }

  void _scheduleAudioReconnect() {
    _audioReconnect?.cancel();
    if (_finished || _stopping) return;
    final shift = _audioAttempts > 4 ? 4 : _audioAttempts;
    final delay = Duration(milliseconds: 200 * (1 << shift));
    _audioReconnect = Timer(delay, () => unawaited(_connectAudio()));
  }

  void _onAudioData(Uint8List data) {
    if (_finished || data.isEmpty) return;
    if (mode == _Transport.batch) {
      _batchBuffer.add(data);
      return;
    }
    final ws = _ws;
    if (ws != null && ws.isOpen) {
      try {
        ws.sendBytes(data);
        return;
      } catch (error) {
        log('[ASR] 流式发送失败：$error');
      }
    }
    if (_pendingStream.length + data.length > _maxStreamBufferBytes) {
      _pendingStream.clear();
      log('[ASR] 流式缓冲超过 1 MiB，丢弃旧音频');
    }
    _pendingStream.add(data);
  }

  // ── Stream ───────────────────────────────────────────────────────────

  Future<bool> _connectStream({required bool initial}) async {
    if (_finished || _stopping) return false;
    final uri = endpoint.streamUri(
      model: settings.model,
      language: settings.language,
    );
    try {
      final ws = await AsrWebSocketConnection.connect(
        uri,
        bearer: apiKey,
        timeout: settings.timeout,
      );
      if (_finished || _stopping) {
        await ws.close();
        return false;
      }
      _ws = ws;
      _wsSub = ws.messages.listen(
        _onWsData,
        onError: _onWsError,
        onDone: _onWsDone,
        cancelOnError: false,
      );
      ws.sendText(<String, Object?>{
        'type': 'start',
        'token': token,
        if (fileId != null) 'fileId': fileId,
      });
      final pending = _pendingStream.takeBytes();
      if (pending.isNotEmpty) ws.sendBytes(pending);
      _reconnectAttempts = 0;
      service._sessionReady(this);
      return true;
    } on AsrTransportException catch (error) {
      if (error.isAuth) {
        service._sessionAuthFailed(this, error.message);
        await _finishWithoutFinal();
        return false;
      }
      if (initial && settings.mode == AsrMode.auto) {
        _downgradeToBatch(error.message);
        return false;
      }
      _scheduleReconnect(error.message);
      return false;
    } catch (error) {
      if (initial && settings.mode == AsrMode.auto) {
        _downgradeToBatch('$error');
        return false;
      }
      _scheduleReconnect('$error');
      return false;
    }
  }

  /// Auto-mode fallback at the take start. Audio buffered while the WS
  /// handshake was in flight is replayed into the first batch window.
  void _downgradeToBatch(String reason) {
    mode = _Transport.batch;
    final buffered = _pendingStream.takeBytes();
    if (buffered.isNotEmpty) _batchBuffer.add(buffered);
    service._noteAutoDowngrade(reason);
  }

  void _onWsData(Object? data) {
    if (_finished) return;
    if (data is! String) {
      log('[ASR] 忽略非文本帧');
      return;
    }
    AsrServerMessage? message;
    try {
      message = AsrServerMessage.tryParse(jsonDecode(data));
    } on FormatException {
      message = null;
    }
    if (message == null) {
      log('[ASR] 忽略无法解析的服务端消息');
      return;
    }
    if (message.token != null && message.token != token) {
      log('[ASR] 忽略 token 不匹配的消息');
      return;
    }
    switch (message.type) {
      case 'ready':
        service._sessionReady(this);
        break;
      case 'partial':
        _handlePartial(message);
        break;
      case 'final':
        _handleFinal(message);
        break;
      case 'error':
        _handleServerError(message);
        break;
      default:
        log('[ASR] 忽略未知消息类型 ${message.type}');
    }
  }

  void _handlePartial(AsrServerMessage message) {
    final segment = (message.text ?? '').trim();
    if (segment.isEmpty) return;
    final combined = _joinText(_textPrefix, segment);
    _lastPartial = combined;
    service._emitPartial(this, combined);
  }

  void _handleFinal(AsrServerMessage message) {
    final text = _joinText(_textPrefix, (message.text ?? '').trim());
    if (!_stopping) {
      // A final before the App asked to stop is a protocol anomaly. Keep the
      // text as a prefix and let the reconnect path continue the same take
      // rather than publishing a premature final.
      _textPrefix = text;
      _lastPartial = text;
      log('[ASR] 收到提前 final，作为重连前缀保留');
      return;
    }
    _finalText = text;
    final completer = _finalCompleter;
    if (completer != null && !completer.isCompleted) completer.complete(text);
    _emitFinalOnce(text);
  }

  void _handleServerError(AsrServerMessage message) {
    final code = message.code ?? 'asr_error';
    if (code == 'auth_failed' ||
        code == 'unauthorized' ||
        code == 'forbidden') {
      service._sessionAuthFailed(this, 'ASR 鉴权失败（$code）');
      unawaited(_finishWithoutFinal());
      return;
    }
    service._emitError(this, code);
  }

  void _onWsError(Object error) {
    log('[ASR] WebSocket 错误：$error');
    // `onDone` follows on every WebSocket failure and owns the reconnect path.
  }

  void _onWsDone() {
    if (_finished) return;
    _ws = null;
    _wsSub?.cancel();
    _wsSub = null;
    if (_stopping) {
      final completer = _finalCompleter;
      if (completer != null && !completer.isCompleted) completer.complete(null);
      return;
    }
    if (_lastPartial.isNotEmpty) _textPrefix = _lastPartial;
    _scheduleReconnect('WebSocket 关闭');
  }

  void _scheduleReconnect(String reason) {
    if (_stopping || _finished) return;
    _reconnectAttempts++;
    if (_reconnectAttempts > _maxReconnectAttempts) {
      service._sessionLost(this, 'ASR 连接中断，重连 $_maxReconnectAttempts 次失败');
      unawaited(_finishWithoutFinal());
      return;
    }
    service._sessionRecovering(
      this,
      'ASR 连接中断，正在重连（$_reconnectAttempts/$_maxReconnectAttempts）…',
    );
    final delay = Duration(milliseconds: 250 * (1 << (_reconnectAttempts - 1)));
    log('[ASR] 连接中断（$reason），${delay.inMilliseconds}ms 后重连');
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      if (_stopping || _finished || _ws != null) return;
      unawaited(_connectStream(initial: false));
    });
  }

  // ── Batch ────────────────────────────────────────────────────────────

  void _startBatch() {
    if (_finished || _stopping) return;
    _chunkTimer?.cancel();
    final seconds = settings.chunkSeconds.clamp(
      AsrSettings.minChunkSeconds,
      AsrSettings.maxChunkSeconds,
    );
    _chunkTimer = Timer.periodic(Duration(seconds: seconds), (_) {
      _dispatchChunk();
    });
    service._sessionReady(this);
  }

  void _dispatchChunk() {
    if (_finished) return;
    final raw = _batchBuffer.takeBytes();
    if (raw.isEmpty) return;
    _enqueuePost(raw);
  }

  void _enqueuePost(List<int> raw) {
    final next = _postChain.then((_) => _postChunk(raw));
    _postChain = next.catchError((Object _) {});
  }

  Future<void> _postChunk(List<int> raw) async {
    if (_finished) return;
    final pcm16 = _downsampler.process(raw);
    if (pcm16.isEmpty) return;
    final wav = buildWav16k(pcm16);
    try {
      final text = await service._httpClient.transcribeWav(
        endpoint.transcriptionsUri,
        wavBytes: wav,
        bearer: apiKey,
        model: settings.model,
        language: settings.language,
        timeout: settings.timeout,
      );
      if (text.isNotEmpty) {
        _batchText = _joinText(_batchText, text);
        service._emitPartial(this, _batchText);
      }
      service._onBatchUploadVerified();
      service._sessionReady(this);
    } on AsrTransportException catch (error) {
      log('[ASR] 批量分块失败：${error.message}');
      if (error.isAuth) {
        service._sessionAuthFailed(this, error.message);
        await _finishWithoutFinal();
      } else {
        service._sessionBatchFailed(this, error.message);
        service._emitError(this, 'batch_failed');
      }
    } catch (error) {
      log('[ASR] 批量分块异常：$error');
      service._sessionBatchFailed(this, '$error');
      service._emitError(this, 'batch_failed');
    }
  }

  // ── Stop / abort ─────────────────────────────────────────────────────

  Future<void> stop() {
    final existing = _stopFuture;
    if (existing != null) return existing;
    final operation = _stopInternal().whenComplete(() => _finished = true);
    _stopFuture = operation;
    return operation;
  }

  Future<void> _stopInternal() async {
    if (_aborted) {
      _finished = true;
      service._onSessionDone(token);
      return;
    }
    _stopping = true;
    _chunkTimer?.cancel();
    _chunkTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    // Drain the PcmTap loopback tail before telling the service to stop. The
    // bridge/tap path is already ~1.5 s behind the device, so the last frames
    // are typically still queued here when the transport ends.
    if (tailDrain > Duration.zero) {
      await Future<void>.delayed(tailDrain);
    }
    _audioReconnect?.cancel();
    _audioReconnect = null;
    final audio = _audio;
    _audio = null;
    try {
      audio?.destroy();
    } catch (_) {}

    if (_aborted) {
      _finished = true;
      service._onSessionDone(token);
      return;
    }

    if (mode == _Transport.stream) {
      await _stopStream();
    } else {
      await _stopBatch();
    }
    _finished = true;
    service._onSessionDone(token);
  }

  Future<void> _stopStream() async {
    final ws = _ws;
    String text;
    if (ws != null && ws.isOpen) {
      final completer = _finalCompleter ??= Completer<String?>();
      try {
        ws.sendText(<String, Object?>{'type': 'stop', 'token': token});
      } catch (error) {
        log('[ASR] 发送 stop 失败：$error');
      }
      String? received;
      try {
        received = await completer.future.timeout(finalTimeout);
      } on TimeoutException {
        log(
          '[ASR] final 超时（${finalTimeout.inMilliseconds}ms），'
          '使用本地草稿兜底',
        );
        received = null;
      }
      _wsSub?.cancel();
      _wsSub = null;
      _ws = null;
      await ws.close();
      text = received ?? _finalText ?? _lastPartial;
    } else {
      text = _finalText ?? _lastPartial;
    }
    _emitFinalOnce(text);
  }

  Future<void> _stopBatch() async {
    _chunkTimer?.cancel();
    _chunkTimer = null;
    try {
      await _postChain.timeout(finalTimeout);
    } on TimeoutException {
      log('[ASR] 等待批量分块超时，继续发送尾块');
    } catch (_) {}
    final tail = _batchBuffer.takeBytes();
    if (tail.isNotEmpty) {
      _enqueuePost(tail);
      try {
        await _postChain.timeout(finalTimeout);
      } on TimeoutException {
        log('[ASR] 尾块转写超时，使用已累积文本兜底');
      } catch (_) {}
    }
    _emitFinalOnce(_batchText);
  }

  Future<void> _finishWithoutFinal() async {
    if (_finished) return;
    await abort();
  }

  /// Tears the session down without emitting a final (setting off, shutdown,
  /// auth failure, or reconnect exhaustion).
  Future<void> abort() async {
    if (_finished) return;
    _aborted = true;
    _stopping = true;
    _finished = true;
    _chunkTimer?.cancel();
    _chunkTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _audioReconnect?.cancel();
    _audioReconnect = null;
    final audio = _audio;
    _audio = null;
    try {
      audio?.destroy();
    } catch (_) {}
    final sub = _wsSub;
    _wsSub = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    final ws = _ws;
    _ws = null;
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }
    service._onSessionDone(token);
  }

  void _emitFinalOnce(String text) {
    if (_finalEmitted) return;
    _finalEmitted = true;
    service._emitFinal(this, text);
  }

  /// Joins stream segments without injecting spaces inside CJK runs.
  static String _joinText(String prefix, String next) {
    final left = prefix.trim();
    final right = next.trim();
    if (left.isEmpty) return right;
    if (right.isEmpty) return left;
    final last = left.codeUnitAt(left.length - 1);
    final first = right.codeUnitAt(0);
    final latinBoundary =
        ((last >= 0x30 && last <= 0x39) ||
            (last >= 0x41 && last <= 0x5a) ||
            (last >= 0x61 && last <= 0x7a)) &&
        ((first >= 0x30 && first <= 0x39) ||
            (first >= 0x41 && first <= 0x5a) ||
            (first >= 0x61 && first <= 0x7a));
    return latinBoundary ? '$left $right' : '$left$right';
  }
}
