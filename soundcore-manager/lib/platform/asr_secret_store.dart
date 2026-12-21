// Public named parameters stay readable ("channel", "probeTimeout") while the
// fields stay private, so an initializing formal (`this._channel`) cannot be
// used here.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_paths.dart';
import 'asr_config.dart';
import '../l10n/app_l10n.dart';

/// Backend that currently holds the API key.
enum AsrSecretBackend {
  keychain,
  file,
  memory;

  String get wireName => switch (this) {
    AsrSecretBackend.keychain => 'keychain',
    AsrSecretBackend.file => AsrSettings.apiKeyRefFile,
    AsrSecretBackend.memory => 'memory',
  };

  String get label => switch (this) {
    AsrSecretBackend.keychain => AppL10n.current.asrSecretBackendKeychain,
    AsrSecretBackend.file => AppL10n.current.asrSecretBackendFile,
    AsrSecretBackend.memory => AppL10n.current.asrSecretBackendMemory,
  };
}

/// Result of probing whether the Keychain is usable.
@immutable
class AsrSecretProbe {
  const AsrSecretProbe.available({this.status})
    : available = true,
      reason = null;

  const AsrSecretProbe.unavailable(this.reason, {this.status})
    : available = false;

  final bool available;
  final String? reason;

  /// OSStatus reported by the platform channel, when known.
  final int? status;

  bool get isMissingEntitlement => status == -34018;
}

/// Minimal secret storage contract so both the Keychain path and the in-memory
/// fallback are injectable in tests.
abstract class AsrSecretStore {
  AsrSecretBackend get backend;

  /// Whether this backend can currently store/read a secret.
  Future<AsrSecretProbe> probe();

  Future<String?> read();

  Future<bool> write(String secret);

  Future<void> delete();
}

/// Optional capability: stores that can report whether deletion succeeded.
///
/// Kept separate from [AsrSecretStore] so existing best-effort stores (and test
/// doubles that only implement the base contract) keep working; callers fall
/// back to "delete() completed" when this capability is absent.
abstract class AsrSecretStoreDeletion {
  Future<bool> deleteWithResult();
}

/// macOS Data Protection Keychain via the `soundcore/keychain` MethodChannel
/// (Swift side uses Security.framework).
///
/// The channel is fixed to one service/account pair; callers cannot address
/// arbitrary keychain items.
class KeychainAsrSecretStore implements AsrSecretStore, AsrSecretStoreDeletion {
  KeychainAsrSecretStore({
    MethodChannel? channel,
    Duration probeTimeout = const Duration(seconds: 3),
    String? account,
  }) : _channel = channel,
       _probeTimeout = probeTimeout,
       _account = account == null || account.isEmpty
           ? KeychainAsrSecretStore.account
           : account;

  static const String channelName = 'soundcore/keychain';

  /// Must match `AsrKeychainChannel` in macos/Runner.
  static const String service = 'io.github.lionelsy.d3200bridge.asr';
  static const String account = 'api-key';

  final MethodChannel? _channel;
  final Duration _probeTimeout;
  final String _account;

  /// The Keychain account this store addresses (`api-key` by default).
  String get accountName => _account;

  bool get usesDefaultAccount => _account == KeychainAsrSecretStore.account;

  Map<String, Object?>? _accountArgs() =>
      usesDefaultAccount ? null : <String, Object?>{'account': _account};

  MethodChannel get _effectiveChannel =>
      _channel ?? const MethodChannel(channelName);

  @override
  AsrSecretBackend get backend => AsrSecretBackend.keychain;

  @override
  Future<AsrSecretProbe> probe() async {
    if (!Platform.isMacOS) {
      return AsrSecretProbe.unavailable(
        AppL10n.current.asrSecretKeychainOnlyMacos,
      );
    }
    try {
      final result = await _effectiveChannel
          .invokeMethod<Object?>('probe')
          .timeout(_probeTimeout);
      if (result is Map && result['available'] == true) {
        final status = result['status'];
        return AsrSecretProbe.available(status: status is int ? status : null);
      }
      final status = result is Map && result['status'] is int
          ? result['status'] as int
          : null;
      final message = result is Map && result['message'] is String
          ? result['message'] as String
          : null;
      final l = AppL10n.current;
      return AsrSecretProbe.unavailable(
        message ??
            (status == null
                ? l.asrSecretKeychainUnavailable
                : l.asrSecretKeychainUnavailableStatus(status)),
        status: status,
      );
    } on TimeoutException {
      return AsrSecretProbe.unavailable(
        AppL10n.current.asrSecretKeychainProbeTimeout,
      );
    } on MissingPluginException {
      return AsrSecretProbe.unavailable(
        AppL10n.current.asrSecretKeychainChannelMissing,
      );
    } on PlatformException catch (error) {
      final status = error.details is int ? error.details as int : null;
      return AsrSecretProbe.unavailable(
        error.message ?? AppL10n.current.asrSecretKeychainProbeFailed,
        status: status,
      );
    } catch (error) {
      return AsrSecretProbe.unavailable(
        AppL10n.current.asrSecretKeychainProbeFailedWithError('$error'),
      );
    }
  }

  @override
  Future<String?> read() async {
    if (!Platform.isMacOS) return null;
    try {
      final value = await _effectiveChannel
          .invokeMethod<String?>('get', _accountArgs())
          .timeout(_probeTimeout);
      return value;
    } on TimeoutException {
      return null;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> write(String secret) async {
    if (!Platform.isMacOS) return false;
    if (secret.isEmpty) return false;
    try {
      final args = <String, Object?>{'value': secret};
      if (!usesDefaultAccount) args['account'] = _account;
      final written = await _effectiveChannel
          .invokeMethod<bool>('set', args)
          .timeout(_probeTimeout);
      return written == true;
    } on TimeoutException {
      return false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> delete() async {
    if (!Platform.isMacOS) return;
    try {
      await _effectiveChannel
          .invokeMethod<void>('delete', _accountArgs())
          .timeout(_probeTimeout);
    } on TimeoutException {
      // Best effort: a missing item is not an error.
    } on MissingPluginException {
      // Channel absent on unsupported builds.
    } on PlatformException {
      // Best effort.
    } catch (_) {
      // Best effort.
    }
  }

  /// Whether an item for [accountName] exists (new platform `exists` call).
  ///
  /// Missing plugin / platform errors fail closed to false.
  Future<bool> exists() async {
    if (!Platform.isMacOS) return false;
    try {
      final args = _accountArgs();
      final value = await (args == null
              ? _effectiveChannel.invokeMethod<bool>('exists')
              : _effectiveChannel.invokeMethod<bool>('exists', args))
          .timeout(_probeTimeout);
      return value == true;
    } on TimeoutException {
      return false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> deleteWithResult() async {
    if (!Platform.isMacOS) return true;
    try {
      await _effectiveChannel
          .invokeMethod<void>('delete', _accountArgs())
          .timeout(_probeTimeout);
      return true;
    } on TimeoutException {
      return false;
    } on MissingPluginException {
      // No channel means the item cannot be confirmed as deleted.
      return false;
    } on PlatformException {
      return false;
    } catch (_) {
      return false;
    }
  }
}

/// Persists the API key in a 0600 file inside the App container.
///
/// The Data Protection Keychain is unavailable in ad-hoc signed sandbox builds
/// (OSStatus -34018). Falling back to process memory there forced the user to
/// re-enter the key after every restart, so the key is written to
/// `<support>/AnkerRecorder/asr_api_key` instead: same container, owner-read/
/// write only, atomic tmp→rename replacement. [AppPaths] is the only path
/// resolver, so the write can never leave the App container.
class FileAsrSecretStore implements AsrSecretStore, AsrSecretStoreDeletion {
  FileAsrSecretStore({Future<File> Function()? fileResolver})
    : _fileResolver = fileResolver ?? _defaultFile;

  /// File name under `<support>/AnkerRecorder`.
  static const String keyFileName = 'asr_api_key';

  /// POSIX 0600.
  static const int ownerReadWriteMode = 0x180;

  final Future<File> Function() _fileResolver;

  static Future<File> _defaultFile() => AppPaths.supportFile(keyFileName);

  /// Monotonic suffix for probe temp files.
  ///
  /// A fixed `*.probe` name makes concurrent probes delete each other's file
  /// before it is stat'ed, which turns "container writable" into a false
  /// "cannot set 0600" degradation.
  static int _probeSequence = 0;

  @override
  AsrSecretBackend get backend => AsrSecretBackend.file;

  @override
  Future<AsrSecretProbe> probe() async {
    File? probeFile;
    try {
      final file = await _fileResolver();
      await file.parent.create(recursive: true);
      probeFile = File('${file.path}.probe.$pid.${++_probeSequence}');
      await probeFile.writeAsString('ok', flush: true);
      final restricted = _restrictToOwner(probeFile.path);
      final mode = (await probeFile.stat()).mode & 0x1FF;
      if (!restricted || mode != ownerReadWriteMode) {
        return AsrSecretProbe.unavailable(
          AppL10n.current.asrSecretFileChmodFailed,
        );
      }
      return const AsrSecretProbe.available();
    } catch (error) {
      return AsrSecretProbe.unavailable(
        AppL10n.current.asrSecretFileUnavailable('$error'),
      );
    } finally {
      try {
        // Delete this probe's own temp file only; the stored key is never
        // touched here.
        await probeFile?.delete();
      } catch (_) {
        // Best effort: a probe that died early must not shadow a later one.
      }
    }
  }

  @override
  Future<String?> read() async {
    try {
      final file = await _fileResolver();
      if (!await file.exists()) return null;
      // Repair a loose mode left by an older build/umask before returning the
      // key (best effort; the content is still readable).
      _restrictToOwner(file.path);
      final value = (await file.readAsString()).trim();
      return value.isEmpty ? null : value;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> write(String secret) async {
    if (secret.isEmpty) return false;
    File? temp;
    try {
      final file = await _fileResolver();
      await file.parent.create(recursive: true);
      temp = File('${file.path}.tmp');
      // The plaintext must never exist in a file that is not 0600 yet.
      // Creating the empty file and restricting its mode are both synchronous:
      // no other task can observe the file between the two syscalls, and the
      // secret is only written after the mode is 0600. (Writing first and
      // chmod-ing afterwards leaves plaintext world-readable for the duration
      // of the write.)
      if (temp.existsSync()) temp.deleteSync();
      temp.createSync();
      if (!_restrictToOwner(temp.path)) {
        await temp.delete();
        return false;
      }
      await temp.writeAsString(secret, flush: true);
      // Rename replaces atomically: a crash leaves either the old key or the
      // complete new one, never a truncated file.
      await temp.rename(file.path);
      _restrictToOwner(file.path);
      return true;
    } catch (_) {
      try {
        await temp?.delete();
      } catch (_) {
        // Best effort.
      }
      return false;
    }
  }

  Future<bool> exists() async {
    try {
      final file = await _fileResolver();
      return await file.exists();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> delete() async {
    try {
      final file = await _fileResolver();
      for (final path in [file.path, '${file.path}.tmp']) {
        final target = File(path);
        if (await target.exists()) await target.delete();
      }
    } catch (_) {
      // Best effort: a missing file is not an error.
    }
  }

  @override
  Future<bool> deleteWithResult() async {
    try {
      final file = await _fileResolver();
      for (final path in [file.path, '${file.path}.tmp']) {
        final target = File(path);
        if (await target.exists()) await target.delete();
      }
      // A missing file is already the desired end state.
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// Sets [path] to 0600 with the host libc for profile-scoped secret files.
bool restrictAsrSecretFileToOwner(String path) => _restrictToOwner(path);

/// Sets [path] to 0600 with the host libc. Dart has no chmod API; the lookup is
/// local only and never spawns a process.
bool _restrictToOwner(String path) {
  try {
    final bytes = utf8.encode(path);
    final allocated = _NativeMemory.malloc(bytes.length + 1);
    if (allocated == nullptr) return false;
    try {
      final pointer = allocated.cast<Uint8>();
      final view = pointer.asTypedList(bytes.length + 1);
      view.setRange(0, bytes.length, bytes);
      view[bytes.length] = 0;
      return _NativeMemory.chmod(pointer, FileAsrSecretStore.ownerReadWriteMode) ==
          0;
    } finally {
      _NativeMemory.free(allocated);
    }
  } catch (_) {
    return false;
  }
}

/// Minimal libc bindings used for the 0600 permission bit.
class _NativeMemory {
  static final DynamicLibrary _lib = DynamicLibrary.process();
  static final _ChmodDart _chmod = _lib
      .lookupFunction<_ChmodNative, _ChmodDart>('chmod');
  static final _MallocDart _malloc = _lib
      .lookupFunction<_MallocNative, _MallocDart>('malloc');
  static final _FreeDart _free = _lib
      .lookupFunction<_FreeNative, _FreeDart>('free');

  static int chmod(Pointer<Uint8> path, int mode) => _chmod(path, mode);
  static Pointer<Void> malloc(int size) => _malloc(size);
  static void free(Pointer<Void> pointer) => _free(pointer);
}

typedef _ChmodNative = Int32 Function(Pointer<Uint8> path, Uint16 mode);
typedef _ChmodDart = int Function(Pointer<Uint8> path, int mode);
typedef _MallocNative = Pointer<Void> Function(IntPtr size);
typedef _MallocDart = Pointer<Void> Function(int size);
typedef _FreeNative = Void Function(Pointer<Void> pointer);
typedef _FreeDart = void Function(Pointer<Void> pointer);

/// Last-resort fallback when even the App container file is unwritable.
///
/// The secret stays in process memory only: never on disk, never in
/// `asr_settings.json`, never logged. The user must re-enter it after a restart.
class MemoryAsrSecretStore implements AsrSecretStore, AsrSecretStoreDeletion {
  MemoryAsrSecretStore({String? initial}) : _secret = initial;

  String? _secret;

  @override
  AsrSecretBackend get backend => AsrSecretBackend.memory;

  bool get hasSecret => (_secret ?? '').isNotEmpty;

  @override
  Future<AsrSecretProbe> probe() async => const AsrSecretProbe.available();

  @override
  Future<String?> read() async => _secret;

  @override
  Future<bool> write(String secret) async {
    if (secret.isEmpty) return false;
    _secret = secret;
    return true;
  }

  @override
  Future<void> delete() async {
    _secret = null;
  }

  Future<bool> exists() async => _secret != null && _secret!.trim().isNotEmpty;

  @override
  Future<bool> deleteWithResult() async {
    _secret = null;
    return true;
  }
}

/// Maps a persisted `apiKeyRef` onto its backend without probing.
///
/// Null means "anonymous" (empty ref) or an unknown/legacy ref; callers must
/// treat the latter as fail-closed instead of guessing a backend.
AsrSecretBackend? backendForSecretRef(String? ref) {
  return switch (ref) {
    null || '' => null,
    AsrSettings.apiKeyRefKeychain => AsrSecretBackend.keychain,
    AsrSettings.apiKeyRefFile => AsrSecretBackend.file,
    AsrSettings.apiKeyRefMemory => AsrSecretBackend.memory,
    _ => null,
  };
}

/// Builds the store pointed at by [ref]. Construction only: no probe, no
/// availability re-ordering. Unknown refs return null.
///
/// [memoryStore] must be the service-wide instance so a `memory` ref reads
/// back exactly what earlier writes stored for this process.
AsrSecretStore? storeForSecretRef(
  String ref, {
  MethodChannel? keychainChannel,
  Duration probeTimeout = const Duration(seconds: 3),
  FileAsrSecretStore? fileStore,
  MemoryAsrSecretStore? memoryStore,
}) {
  return switch (backendForSecretRef(ref)) {
    AsrSecretBackend.keychain => KeychainAsrSecretStore(
      channel: keychainChannel,
      probeTimeout: probeTimeout,
    ),
    AsrSecretBackend.file => fileStore ?? FileAsrSecretStore(),
    AsrSecretBackend.memory => memoryStore ?? MemoryAsrSecretStore(),
    null => null,
  };
}

/// Resolves the secret backend once per service lifetime.
///
/// Order: caller override (tests) → macOS Data Protection Keychain → 0600 file
/// inside the App container → process memory. The Keychain probe is capped at
/// three seconds; every fallback logs why it happened. The file fallback is
/// what keeps the key across an ad-hoc sandbox restart; memory is only used
/// when the container itself is unwritable.
Future<AsrSecretStore> resolveAsrSecretStore({
  AsrSecretStore? override,
  MethodChannel? keychainChannel,
  Duration probeTimeout = const Duration(seconds: 3),
  void Function(String message)? log,
  FileAsrSecretStore? fileStore,
  MemoryAsrSecretStore? memoryStore,
}) async {
  if (override != null) {
    final probe = await override.probe();
    if (!probe.available) {
      log?.call(
        '[ASR] secret backend ${override.backend.wireName} unavailable: '
        '${probe.reason}',
      );
    }
    return override;
  }
  final keychain = KeychainAsrSecretStore(
    channel: keychainChannel,
    probeTimeout: probeTimeout,
  );
  final probe = await keychain.probe();
  if (probe.available) return keychain;
  final status = probe.status;
  final statusText = status == null ? '' : '（OSStatus $status）';
  final fileFallback = fileStore ?? FileAsrSecretStore();
  final fileProbe = await fileFallback.probe();
  if (fileProbe.available) {
    log?.call(
      '[ASR] Keychain 不可用$statusText：${probe.reason ?? "unknown"}；'
      '回退到 App 容器内 0600 文件（${FileAsrSecretStore.keyFileName}），'
      '重启后无需重新填写',
    );
    return fileFallback;
  }
  log?.call(
    '[ASR] Keychain 不可用$statusText：${probe.reason ?? "unknown"}；'
    '容器内 0600 文件也不可用（${fileProbe.reason ?? "unknown"}）；'
    'API Key 仅保存在内存（不落盘），重启后需重新填写',
  );
  return memoryStore ?? MemoryAsrSecretStore();
}
