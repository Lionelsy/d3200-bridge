import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'app_paths.dart';
import 'asr_config.dart';
import 'asr_profile.dart';
import 'asr_secret_bundle.dart';
import 'asr_secret_store.dart';

/// Optional capability: stores that can report whether deletion succeeded.
abstract class AsrSecretBundleStoreDeletion {
  Future<bool> deleteWithResult();
}

/// Storage contract for one profile's [AsrSecretBundle].
abstract class AsrSecretBundleStore {
  AsrSecretBackend get backend;

  Future<AsrSecretProbe> probe();

  /// Returns null when no item exists or the stored JSON is unreadable.
  Future<AsrSecretBundle?> read();

  /// Rejects invalid (control characters/non-ASCII) or empty bundles.
  Future<bool> write(AsrSecretBundle bundle);

  Future<void> delete();

  Future<bool> exists();
}

/// Same Keychain channel/service as the legacy store, addressed by account
/// `profile.<profileId>`.
///
/// Legacy `api-key` migration is handled by the platform channel only for the
/// default account; profile-scoped accounts never trigger it.
class KeychainAsrSecretBundleStore
    implements AsrSecretBundleStore, AsrSecretBundleStoreDeletion {
  KeychainAsrSecretBundleStore({
    required String profileId,
    MethodChannel? channel,
    Duration probeTimeout = const Duration(seconds: 3),
  }) : profileId = profileId,
       account = accountFor(profileId),
       _store = KeychainAsrSecretStore(
         channel: channel,
         probeTimeout: probeTimeout,
         account: accountFor(profileId),
       );

  static String accountFor(String profileId) => 'profile.$profileId';

  final String profileId;
  final String account;
  final KeychainAsrSecretStore _store;

  @override
  AsrSecretBackend get backend => AsrSecretBackend.keychain;

  @override
  Future<AsrSecretProbe> probe() => _store.probe();

  @override
  Future<AsrSecretBundle?> read() async {
    final raw = await _store.read();
    if (raw == null) return null;
    return AsrSecretBundle.tryParse(raw);
  }

  @override
  Future<bool> write(AsrSecretBundle bundle) async {
    if (!bundle.isValid || bundle.isEmpty) return false;
    return _store.write(bundle.toJsonString());
  }

  @override
  Future<void> delete() => _store.delete();

  @override
  Future<bool> exists() => _store.exists();

  @override
  Future<bool> deleteWithResult() => _store.deleteWithResult();
}

/// One strict 0600 JSON file per profile under
/// `<support>/AnkerRecorder/asr_secrets/<profileId>.json`.
class FileAsrSecretBundleStore
    implements AsrSecretBundleStore, AsrSecretBundleStoreDeletion {
  FileAsrSecretBundleStore({
    required String profileId,
    Future<File> Function()? fileResolver,
  }) : profileId = profileId,
       _fileResolver =
           fileResolver ?? (() => AppPaths.asrSecretBundleFile(profileId));

  final String profileId;
  final Future<File> Function() _fileResolver;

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
      final restricted = restrictAsrSecretFileToOwner(probeFile.path);
      final mode = (await probeFile.stat()).mode & 0x1FF;
      if (!restricted || mode != FileAsrSecretStore.ownerReadWriteMode) {
        return AsrSecretProbe.unavailable(
          'profile secret file cannot be restricted to 0600',
        );
      }
      return const AsrSecretProbe.available();
    } catch (error) {
      return AsrSecretProbe.unavailable(
        'profile secret file unavailable: $error',
      );
    } finally {
      try {
        await probeFile?.delete();
      } catch (_) {
        // Best effort: never touches the stored profile secret.
      }
    }
  }

  @override
  Future<AsrSecretBundle?> read() async {
    try {
      final file = await _fileResolver();
      if (!await file.exists()) return null;
      restrictAsrSecretFileToOwner(file.path);
      final raw = await file.readAsString();
      return AsrSecretBundle.tryParse(raw);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> write(AsrSecretBundle bundle) async {
    if (!bundle.isValid || bundle.isEmpty) return false;
    File? temp;
    try {
      final file = await _fileResolver();
      await file.parent.create(recursive: true);
      temp = File('${file.path}.tmp');
      if (temp.existsSync()) temp.deleteSync();
      temp.createSync();
      if (!restrictAsrSecretFileToOwner(temp.path)) {
        await temp.delete();
        return false;
      }
      await temp.writeAsString(bundle.toJsonString(), flush: true);
      await temp.rename(file.path);
      restrictAsrSecretFileToOwner(file.path);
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

  @override
  Future<void> delete() async {
    try {
      final file = await _fileResolver();
      for (final path in <String>[file.path, '${file.path}.tmp']) {
        final target = File(path);
        if (await target.exists()) await target.delete();
      }
    } catch (_) {
      // Best effort: a missing file is not an error.
    }
  }

  @override
  Future<bool> exists() async {
    try {
      final file = await _fileResolver();
      return await file.exists();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> deleteWithResult() async {
    try {
      final file = await _fileResolver();
      for (final path in <String>[file.path, '${file.path}.tmp']) {
        final target = File(path);
        if (await target.exists()) await target.delete();
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// Process-memory bundle store used only when Keychain and container files
/// are both unavailable.
class MemoryAsrSecretBundleStore
    implements AsrSecretBundleStore, AsrSecretBundleStoreDeletion {
  MemoryAsrSecretBundleStore({AsrSecretBundle? initial})
    : _bundle = initial;

  AsrSecretBundle? _bundle;

  @override
  AsrSecretBackend get backend => AsrSecretBackend.memory;

  bool get hasSecret => _bundle != null && _bundle!.isNotEmpty;

  AsrSecretBundle? get value => _bundle;

  @override
  Future<AsrSecretProbe> probe() async => const AsrSecretProbe.available();

  @override
  Future<AsrSecretBundle?> read() async => _bundle;

  @override
  Future<bool> write(AsrSecretBundle bundle) async {
    if (!bundle.isValid || bundle.isEmpty) return false;
    _bundle = bundle;
    return true;
  }

  @override
  Future<void> delete() async {
    _bundle = null;
  }

  @override
  Future<bool> exists() async => _bundle != null && _bundle!.isNotEmpty;

  @override
  Future<bool> deleteWithResult() async {
    _bundle = null;
    return true;
  }
}

/// Builds the scoped store named by a profile `secretRef`:
/// `keychain:<id>`, `file0600:<id>` or `memory:<id>`.
///
/// Legacy refs (`legacy-keychain`, `legacy-file0600`), null and malformed refs
/// return null so callers can apply the read-only legacy path themselves.
AsrSecretBundleStore? bundleStoreForSecretRef(
  String? ref, {
  MethodChannel? keychainChannel,
  Duration probeTimeout = const Duration(seconds: 3),
  Future<File> Function()? fileResolver,
  MemoryAsrSecretBundleStore? memoryStore,
}) {
  final parsed = AsrSecretRefs.parseScoped(ref);
  if (parsed == null) return null;
  return switch (parsed.backend) {
    'keychain' => KeychainAsrSecretBundleStore(
      profileId: parsed.profileId,
      channel: keychainChannel,
      probeTimeout: probeTimeout,
    ),
    AsrSettings.apiKeyRefFile => FileAsrSecretBundleStore(
      profileId: parsed.profileId,
      fileResolver: fileResolver,
    ),
    AsrSettings.apiKeyRefMemory => memoryStore ?? MemoryAsrSecretBundleStore(),
    _ => null,
  };
}

/// Chooses a bundle backend for a profile being saved: explicit override for
/// tests → Keychain → 0600 file → memory. Never deletes or rewrites legacy
/// storage while probing.
Future<AsrSecretBundleStore> resolveAsrSecretBundleStore({
  required String profileId,
  AsrSecretBundleStore? override,
  MethodChannel? keychainChannel,
  Duration probeTimeout = const Duration(seconds: 3),
  MemoryAsrSecretBundleStore? memoryStore,
  void Function(String message)? log,
}) async {
  if (override != null) {
    await override.probe();
    return override;
  }
  final keychain = KeychainAsrSecretBundleStore(
    profileId: profileId,
    channel: keychainChannel,
    probeTimeout: probeTimeout,
  );
  final keychainProbe = await keychain.probe();
  if (keychainProbe.available) return keychain;
  final keychainReason = (keychainProbe.reason ?? '').trim();
  final keychainStatus = keychainProbe.status;
  log?.call(
    'Keychain unavailable'
    '${keychainStatus == null ? '' : ' (OSStatus $keychainStatus)'}'
    '${keychainReason.isEmpty ? '' : ': $keychainReason'}',
  );
  final file = FileAsrSecretBundleStore(profileId: profileId);
  final fileProbe = await file.probe();
  if (fileProbe.available) {
    log?.call('keychain unavailable; using 0600 container file');
    return file;
  }
  final fileReason = (fileProbe.reason ?? '').trim();
  log?.call(
    'container file unavailable'
    '${fileReason.isEmpty ? '' : ': $fileReason'}; using process memory',
  );
  return memoryStore ?? MemoryAsrSecretBundleStore();
}
