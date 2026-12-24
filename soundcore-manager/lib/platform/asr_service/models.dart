part of '../asr_service.dart';

bool _usesProfileAdapterProvider(String provider) =>
    provider == AsrProviderIds.openAi ||
    provider == AsrProviderIds.doubaoStream ||
    provider == AsrProviderIds.xfyunIat ||
    provider == AsrProviderIds.xfyunLfasr ||
    provider == AsrProviderIds.xfyunRtasr;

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
    this.segments,
    this.draftText,
  });

  final String type; // partial | final | error
  final int takeToken;
  final int? fileId;
  final String? text;
  final int? gaps;
  final String? code;

  /// Timestamped completed segments for local live partials or finals.
  final List<TranscriptSegment>? segments;

  /// In-progress streaming draft for local live partials, when available.
  final String? draftText;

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

/// Outcome class of one explicit 「发送测试音频」 upload.
///
/// Every failure mode has its own kind so the settings page never has to parse
/// strings, and no branch ever exposes the server body or the API key.
enum AsrTranscriptionTestKind {
  /// The service accepted the upload and returned recognizable text.
  success,

  /// HTTP 2xx but the recognized text was empty.
  emptyText,

  /// HTTP 2xx but the payload was JSON/an array, not transcription text.
  notText,

  /// The form address cannot be parsed as an http(s)/ws(s) root.
  invalidUrl,

  /// A never-saved address was entered without an API key (the saved key is
  /// never sent to a different host).
  keyRequired,

  /// The stored key exists but cannot be used right now (Keychain unavailable,
  /// pending save, …). [AsrTranscriptionTestResult.message] is the existing
  /// fail-closed explanation from [_ensureKey].
  keyUnavailable,

  /// HTTP 401/403.
  authFailed,

  /// Any other non-2xx HTTP status; [AsrTranscriptionTestResult.statusCode] is
  /// set.
  httpFailure,

  /// Connect/response timeout.
  timeout,

  /// Socket/TLS/other transport failure.
  network,

  /// Another test call is still in flight.
  busy,

  /// A settings save changed the credentials while the request was in flight.
  stale,
}

/// Result of [AsrService.testTranscription].
@immutable
class AsrTranscriptionTestResult {
  const AsrTranscriptionTestResult({
    required this.kind,
    required this.message,
    this.text,
    this.statusCode,
  });

  final AsrTranscriptionTestKind kind;

  /// User-facing explanation; never contains the response body or the key.
  final String message;

  /// Sanitized recognized text, only for [AsrTranscriptionTestKind.success].
  final String? text;

  /// Transport status code, when there was an HTTP response.
  final int? statusCode;

  bool get isSuccess => kind == AsrTranscriptionTestKind.success;
}

/// Keeps decoded PCM16 bytes in sample alignment while the stream transport is
/// offline or a send fails.
///
/// Complete samples live in an even-length buffer; at most one unpaired byte
/// is kept as [danglingByte] and paired with the next incoming byte. When the
/// total pending bytes would exceed [maxBytes], only the oldest complete
/// samples are dropped (reported once through [onOverflow]); the dangling byte
/// is preserved so alignment survives. [sendOrdered] always flushes buffered
/// bytes before new data and rebuffers everything that was not delivered.
@visibleForTesting
class Pcm16StreamBuffer {
  Pcm16StreamBuffer({this.maxBytes = 1024 * 1024, this.onOverflow});

  final int maxBytes;
  final void Function(int droppedCompleteBytes)? onOverflow;
  final BytesBuilder _complete = BytesBuilder(copy: true);
  int? _dangling;

  /// Bytes of complete PCM16 samples currently buffered (always even).
  int get bufferedBytes => _complete.length;

  /// The single unpaired trailing byte, if any.
  int? get danglingByte => _dangling;

  /// Takes the complete sample bytes, leaving [danglingByte] in place.
  Uint8List take() {
    if (_complete.isEmpty) return Uint8List(0);
    return _complete.takeBytes();
  }

  /// Takes complete samples plus [danglingByte] last (may be odd-length) and
  /// clears the buffer.
  Uint8List takeWithDangling() {
    final dangling = _dangling;
    _dangling = null;
    if (dangling == null) return take();
    final complete = _complete.isEmpty ? Uint8List(0) : _complete.takeBytes();
    final out = Uint8List(complete.length + 1);
    out.setRange(0, complete.length, complete);
    out[complete.length] = dangling;
    return out;
  }

  void add(Uint8List data) {
    if (data.isEmpty) return;
    final dangling = _dangling;
    final pending =
        _complete.length + (dangling == null ? 0 : 1) + data.length;
    if (pending > maxBytes) {
      final dropped = _complete.length;
      _complete.clear();
      onOverflow?.call(dropped);
    }
    var start = 0;
    var carry = _dangling;
    if (carry != null) {
      _complete
        ..addByte(carry)
        ..addByte(data[0]);
      carry = null;
      start = 1;
    }
    final remaining = data.length - start;
    if (remaining > 0) {
      final evenEnd = start + (remaining - (remaining & 1));
      if (evenEnd > start) {
        _complete.add(Uint8List.sublistView(data, start, evenEnd));
      }
      if (remaining & 1 == 1) {
        carry = data[data.length - 1];
      }
    }
    _dangling = carry;
  }

  /// Sends buffered bytes first, then [data], through [send].
  ///
  /// Returns true only when every byte was accepted. On failure nothing is
  /// lost: bytes that were not delivered are put back in their original order.
  bool sendOrdered(void Function(Uint8List bytes) send, Uint8List data) {
    final pending = takeWithDangling();
    if (pending.isNotEmpty) {
      try {
        send(pending);
      } catch (_) {
        add(pending);
        add(data);
        return false;
      }
    }
    if (data.isEmpty) return true;
    try {
      send(data);
      return true;
    } catch (_) {
      add(data);
      return false;
    }
  }
}

/// Outcome of [AsrService.openLocalTranscription]: either a ready
/// [AsrLocalClient] or the user-facing reason it cannot run.
@immutable
class AsrLocalOpen {
  const AsrLocalOpen._({this.client, this.unavailableReason});

  const AsrLocalOpen.ready(AsrLocalClient client) : this._(client: client);

  const AsrLocalOpen.unavailable(String reason)
    : this._(unavailableReason: reason);

  final AsrLocalClient? client;
  final String? unavailableReason;

  bool get isReady => client != null;
}

/// Callbacks supplied while a profile adapter transcribes one local file.
@immutable
class AsrLocalPcmCallbacks {
  const AsrLocalPcmCallbacks({
    required this.onProgress,
    required this.isCancelled,
    required this.verifyUnchanged,
    required this.onNotice,
    this.onSegments,
  });

  final void Function(double fraction) onProgress;
  final bool Function() isCancelled;
  final Future<void> Function() verifyUnchanged;
  final void Function(String noticeKey) onNotice;

  /// Optional timestamped segments produced by a provider that supports them.
  final void Function(List<TranscriptSegment> segments)? onSegments;
}

/// User-facing failure from a profile-backed local transcription run.
///
/// [message] is already rendered from ARB keys and never contains raw server
/// bodies. [noticeKey] carries an optional semantic notice (for example the
/// iFlytek LFASR-to-dictation fallback) for callers that need to render or
/// test it separately.
class AsrLocalProfileException implements Exception {
  const AsrLocalProfileException(this.message, {this.noticeKey});

  final String message;
  final String? noticeKey;

  @override
  String toString() => 'AsrLocalProfileException($message)';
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

enum _SettingsJobKind { apply, enabled }

/// One queued settings transaction ([AsrService.applySettings] or
/// [AsrService.setEnabled]). Both share one FIFO queue so a toggle and a save
/// can never overlap or overwrite each other on disk.
class _SettingsJob {
  _SettingsJob.apply(
    AsrSettings this.candidate, {
    required this.apiKey,
    required this.clearKey,
    this.enabledOverride,
    this.profileOptions,
  }) : kind = _SettingsJobKind.apply,
       enabled = null,
       result = Completer<AsrSettingsApplyResult>(),
       enabledDone = Completer<void>();

  _SettingsJob.enabled(bool this.enabled)
    : kind = _SettingsJobKind.enabled,
      candidate = null,
      apiKey = null,
      clearKey = false,
      enabledOverride = null,
      profileOptions = null,
      result = Completer<AsrSettingsApplyResult>(),
      enabledDone = Completer<void>();

  final _SettingsJobKind kind;
  final AsrSettings? candidate;
  final String? apiKey;
  final bool clearKey;
  final bool? enabledOverride;
  final Map<String, Object?>? profileOptions;
  final bool? enabled;
  final Completer<AsrSettingsApplyResult> result;
  final Completer<void> enabledDone;

  void complete(AsrSettingsApplyResult value) {
    if (!result.isCompleted) result.complete(value);
  }

  void completeError(Object error, StackTrace stackTrace) {
    if (!result.isCompleted) result.completeError(error, stackTrace);
  }

  void completeEnabled() {
    if (!enabledDone.isCompleted) enabledDone.complete();
  }
}

/// Outcome of one profile save/delete transaction.
enum AsrProfileSaveFailure {
  invalidProfile,
  missingCredentials,
  invalidCredentials,
  unsupportedSchema,
  blocked,
  markFailed,
  configFailed,
  secretUnconfirmed,
  journalClearFailed,
}

/// Result of saving or deleting a transcription profile.
@immutable
class AsrProfileSaveResult {
  const AsrProfileSaveResult({
    required this.ok,
    required this.failure,
    required this.message,
    required this.document,
    this.profile,
  });

  final bool ok;
  final AsrProfileSaveFailure? failure;
  final String message;
  final AsrProfilesDocument document;
  final AsrProfile? profile;

  const AsrProfileSaveResult.ok({
    required this.message,
    required this.document,
    this.profile,
  }) : ok = true,
       failure = null;

  const AsrProfileSaveResult.error({
    required this.failure,
    required this.message,
    required this.document,
    this.profile,
  }) : ok = false;
}

/// Credential completeness for one profile (UI badge, no network).
enum AsrProfileCredentialStatus { complete, missing, unconfirmed }
