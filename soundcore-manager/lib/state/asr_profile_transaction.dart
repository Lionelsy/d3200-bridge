import '../platform/asr_profile.dart';
import '../platform/asr_secret_bundle.dart';
import '../platform/asr_secret_bundle_store.dart';
import '../platform/asr_secret_store.dart';
import 'asr_profile_store.dart';
import 'asr_secret_save_journal.dart';

/// Outcome of one profile/secret transaction. All user-visible copy is mapped
/// by the service layer; this layer only reports the exact failure stage.
enum AsrProfileTxResult {
  committed,
  markFailed,
  configFailed,
  secretUnconfirmed,
  journalClearFailed,
  blocked,
}

/// Journaled write/clear/delete transactions for profile configuration plus
/// its credential bundle.
///
/// Order is fixed by the design blueprint:
///  mark -> write config -> write/clear secret -> (caller memory commit) ->
///  clear marker.
/// Any unconfirmed stage leaves the marker on disk so the service can block
/// preparation fail-closed.
class AsrProfileTransaction {
  AsrProfileTransaction({
    AsrProfileStore? profileStore,
    this.journal = const AsrSecretSaveJournal(),
  }) : profileStore = profileStore ?? AsrProfileStore();

  final AsrProfileStore profileStore;
  final AsrSecretSaveJournal journal;

  /// Persists [updated] into [document] and, when [bundle] / [clearSecret] is
  /// supplied, updates the scoped credential store in the same transaction.
  Future<AsrProfileTxResult> saveProfile({
    required AsrProfilesDocument document,
    required AsrProfile updated,
    AsrSecretBundle? bundle,
    bool clearSecret = false,
    AsrSecretBundleStore? secretStore,
  }) async {
    if (!AsrSecretRefs.isValidProfileId(updated.id)) {
      return AsrProfileTxResult.configFailed;
    }
    if (!AsrSecretRefs.isValidForProfile(updated.secretRef, updated.id)) {
      return AsrProfileTxResult.configFailed;
    }
    if (bundle != null && clearSecret) {
      return AsrProfileTxResult.configFailed;
    }
    final existing = document.profileById(updated.id);
    final profiles = <AsrProfile>[
      for (final profile in document.profiles)
        if (profile.id == updated.id) updated else profile,
    ];
    if (existing == null) profiles.add(updated);
    final nextDocument = document.copyWith(profiles: profiles);

    String? targetRef;
    String? journalOp;
    if (bundle != null) {
      if (!bundle.isValid || bundle.isEmpty) {
        return AsrProfileTxResult.configFailed;
      }
      if (secretStore == null) return AsrProfileTxResult.configFailed;
      final parsed = AsrSecretRefs.parseScoped(updated.secretRef);
      if (parsed == null) return AsrProfileTxResult.configFailed;
      targetRef = updated.secretRef;
      journalOp = AsrSecretSaveRecord.opWrite;
    } else if (clearSecret) {
      final ref = existing?.secretRef ?? updated.secretRef;
      final parsed = AsrSecretRefs.parseScoped(ref);
      if (parsed == null) {
        // Legacy refs are read-only: never delete the pre-profile item.
        targetRef = null;
      } else {
        if (secretStore == null) return AsrProfileTxResult.configFailed;
        targetRef = ref;
        journalOp = AsrSecretSaveRecord.opClear;
      }
    }

    if (journalOp != null) {
      final marked = await journal.markProfile(
        op: journalOp,
        profileId: updated.id,
        targetRef: targetRef,
      );
      if (!marked) return AsrProfileTxResult.markFailed;
    }

    final saved = await profileStore.save(nextDocument);
    if (!saved) {
      if (journalOp != null) await journal.clear();
      return AsrProfileTxResult.configFailed;
    }

    if (bundle != null) {
      final written = await secretStore!.write(bundle);
      if (!written) return AsrProfileTxResult.secretUnconfirmed;
    } else if (journalOp == AsrSecretSaveRecord.opClear) {
      final deleted = await _deleteSecret(secretStore!, targetRef!);
      if (!deleted) return AsrProfileTxResult.secretUnconfirmed;
    }

    if (journalOp != null) {
      final cleared = await journal.clear();
      if (!cleared) return AsrProfileTxResult.journalClearFailed;
    }
    return AsrProfileTxResult.committed;
  }

  /// Deletes [profileId] from [document] (clearing `activeProfileId` when it
  /// pointed at that profile) and removes its scoped credential bundles.
  ///
  /// Legacy refs are never deleted: the pre-profile items stay readable by a
  /// downgraded build.
  Future<AsrProfileTxResult> deleteProfile({
    required AsrProfilesDocument document,
    required String profileId,
    List<AsrSecretBundleStore> secretStores = const <AsrSecretBundleStore>[],
  }) async {
    if (!AsrSecretRefs.isValidProfileId(profileId)) {
      return AsrProfileTxResult.configFailed;
    }
    final existing = document.profileById(profileId);
    if (existing == null) return AsrProfileTxResult.committed;
    final scopedRef = AsrSecretRefs.parseScoped(existing.secretRef) != null
        ? existing.secretRef
        : null;
    final marked = await journal.markProfile(
      op: AsrSecretSaveRecord.opDelete,
      profileId: profileId,
      targetRef: scopedRef,
    );
    if (!marked) return AsrProfileTxResult.markFailed;

    final remaining = <AsrProfile>[
      for (final profile in document.profiles)
        if (profile.id != profileId) profile,
    ];
    final nextDocument = document.copyWith(
      profiles: remaining,
      clearActiveProfileId: document.activeProfileId == profileId,
    );
    final saved = await profileStore.save(nextDocument);
    if (!saved) {
      await journal.clear();
      return AsrProfileTxResult.configFailed;
    }

    for (final store in secretStores) {
      final deleted = await _deleteSecret(store, scopedRef ?? '');
      if (!deleted) return AsrProfileTxResult.secretUnconfirmed;
    }
    if (scopedRef != null && secretStores.isEmpty) {
      // Caller did not supply a store; do not pretend the secret is gone.
      return AsrProfileTxResult.secretUnconfirmed;
    }

    final cleared = await journal.clear();
    if (!cleared) return AsrProfileTxResult.journalClearFailed;
    return AsrProfileTxResult.committed;
  }

  /// Rolls forward an interrupted v2 transaction.
  ///
  /// * `delete`: removes the profile row and deletes the credential referenced
  ///   by `record.targetRef` (reconstructed through [secretStoreResolver] or
  ///   supplied via [secretStoresByProfile]). The journal marker is only
  ///   cleared after the target credential is confirmed gone.
  /// * `clear`: once the configuration row no longer points at the old target,
  ///   deletes the target credential and clears the marker. If the config
  ///   still points at the target (the config write never committed), the
  ///   marker is rolled back so the existing credential remains usable.
  /// * `write`: stays [AsrProfileTxResult.blocked]; the user must re-save with
  ///   credentials (which overwrites the marker in [saveProfile]).
  ///
  /// Returns [AsrProfileTxResult.committed] when there is nothing pending or
  /// the roll-forward completed, [AsrProfileTxResult.blocked] when a marker
  /// must keep blocking preparation, and failure stages otherwise.
  Future<AsrProfileTxResult> recoverPending({
    Map<String, List<AsrSecretBundleStore>> secretStoresByProfile =
        const <String, List<AsrSecretBundleStore>>{},
    AsrSecretBundleStore? Function(String profileId, String? targetRef)?
    secretStoreResolver,
  }) async {
    final record = await journal.read();
    if (record == null) return AsrProfileTxResult.committed;
    if (!record.isV2 || record.profileId == null) {
      return AsrProfileTxResult.blocked;
    }
    final profileId = record.profileId!;
    final targetRef = record.targetRef;
    final scoped = AsrSecretRefs.parseScoped(targetRef);
    if (targetRef != null &&
        targetRef.isNotEmpty &&
        !AsrSecretRefs.isLegacy(targetRef) &&
        (scoped == null || scoped.profileId != profileId)) {
      return AsrProfileTxResult.blocked;
    }
    if (record.isWrite) return AsrProfileTxResult.blocked;
    final document = await profileStore.load();
    if (document.unsupportedSchema || document.corrupt) {
      return AsrProfileTxResult.blocked;
    }
    if (record.isDelete) {
      final existing = document.profileById(profileId);
      if (existing != null || document.activeProfileId == profileId) {
        final remaining = <AsrProfile>[
          for (final profile in document.profiles)
            if (profile.id != profileId) profile,
        ];
        final saved = await profileStore.save(
          document.copyWith(
            profiles: remaining,
            clearActiveProfileId: document.activeProfileId == profileId,
          ),
        );
        if (!saved) return AsrProfileTxResult.configFailed;
      }
    } else if (record.isClear) {
      final existing = document.profileById(profileId);
      if (existing != null && existing.secretRef == targetRef) {
        // The configuration write never committed (crash/failure after the
        // marker was written), so the clear did not happen. Roll the marker
        // back and leave the existing credential intact instead of locking
        // the profile until the user deletes it.
        final cleared = await journal.clear();
        if (!cleared) return AsrProfileTxResult.journalClearFailed;
        return AsrProfileTxResult.committed;
      }
    } else {
      return AsrProfileTxResult.blocked;
    }
    if (scoped != null) {
      final stores = _storesFor(
        profileId: profileId,
        targetRef: targetRef,
        secretStoresByProfile: secretStoresByProfile,
        secretStoreResolver: secretStoreResolver,
      );
      if (stores.isEmpty) return AsrProfileTxResult.secretUnconfirmed;
      for (final store in stores) {
        final deleted = await _deleteSecret(store, targetRef ?? profileId);
        if (!deleted) return AsrProfileTxResult.secretUnconfirmed;
      }
    }
    final cleared = await journal.clear();
    if (!cleared) return AsrProfileTxResult.journalClearFailed;
    return AsrProfileTxResult.committed;
  }

  /// Explicit user action for a blocked profile transaction.
  ///
  /// `delete` / `clear` roll forward (deleting the scoped credential when
  /// required); a pending `write` marker is discarded and its marker cleared.
  /// The caller is expected to refresh its document after this returns.
  Future<AsrProfileTxResult> discardPending({
    Map<String, List<AsrSecretBundleStore>> secretStoresByProfile =
        const <String, List<AsrSecretBundleStore>>{},
    AsrSecretBundleStore? Function(String profileId, String? targetRef)?
    secretStoreResolver,
  }) async {
    final record = await journal.read();
    if (record == null) return AsrProfileTxResult.committed;
    if (!record.isV2 || record.profileId == null) {
      // v1 legacy marker or an unreadable/corrupt marker: explicit discard
      // clears it without guessing a credential target.
      final cleared = await journal.clear();
      return cleared
          ? AsrProfileTxResult.committed
          : AsrProfileTxResult.journalClearFailed;
    }
    if (record.isDelete || record.isClear) {
      final result = await recoverPending(
        secretStoresByProfile: secretStoresByProfile,
        secretStoreResolver: secretStoreResolver,
      );
      if (result != AsrProfileTxResult.blocked &&
          result != AsrProfileTxResult.secretUnconfirmed) {
        return result;
      }
      // A mismatched/unsupported marker or an unavailable/failing secret
      // backend cannot block an explicit user discard: clear the journal so
      // ASR (including local MLX) is never locked out.
      final cleared = await journal.clear();
      return cleared
          ? AsrProfileTxResult.committed
          : AsrProfileTxResult.journalClearFailed;
    }
    if (!record.isWrite) {
      final cleared = await journal.clear();
      return cleared
          ? AsrProfileTxResult.committed
          : AsrProfileTxResult.journalClearFailed;
    }
    final cleared = await journal.clear();
    if (!cleared) return AsrProfileTxResult.journalClearFailed;
    return AsrProfileTxResult.committed;
  }

  List<AsrSecretBundleStore> _storesFor({
    required String profileId,
    required String? targetRef,
    required Map<String, List<AsrSecretBundleStore>> secretStoresByProfile,
    required AsrSecretBundleStore? Function(String profileId, String? targetRef)?
    secretStoreResolver,
  }) {
    final stores = <AsrSecretBundleStore>[];
    final supplied =
        secretStoresByProfile[profileId] ?? const <AsrSecretBundleStore>[];
    for (final store in supplied) {
      if (!stores.contains(store)) stores.add(store);
    }
    final resolved = secretStoreResolver?.call(profileId, targetRef);
    if (resolved != null && !stores.contains(resolved)) stores.add(resolved);
    return stores;
  }

  Future<bool> _deleteSecret(
    AsrSecretBundleStore store,
    String ref,
  ) async {
    if (store is AsrSecretBundleStoreDeletion) {
      final deleted = await (store as AsrSecretBundleStoreDeletion)
          .deleteWithResult();
      if (deleted) return true;
      if (store.backend == AsrSecretBackend.keychain) {
        // On ad-hoc signed builds the Data Protection Keychain returns
        // errSecMissingEntitlement (-34018) and cannot hold or delete items;
        // treat that missing entitlement as non-blocking so users are never
        // trapped in a blocked transaction.
        try {
          final probe = await store.probe();
          if (probe.isMissingEntitlement) return true;
        } catch (_) {
          // Best-effort probe; keep secret unconfirmed on probe failure.
        }
      }
      return false;
    }
    await store.delete();
    return true;
  }
}
