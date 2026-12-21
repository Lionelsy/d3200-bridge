import '../platform/asr_profile.dart';
import '../platform/asr_secret_bundle.dart';
import '../platform/asr_secret_bundle_store.dart';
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

  /// Rolls forward an interrupted v2 delete marker; v2 write/clear markers
  /// stay pending (the caller must ask the user to save again) unless their
  /// configuration row is already gone, in which case we still keep blocking.
  ///
  /// Returns [AsrProfileTxResult.committed] when there is nothing pending or
  /// the delete roll-forward completed, [AsrProfileTxResult.blocked] when a
  /// marker must keep blocking preparation, and failure stages otherwise.
  Future<AsrProfileTxResult> recoverPending({
    Map<String, List<AsrSecretBundleStore>> secretStoresByProfile =
        const <String, List<AsrSecretBundleStore>>{},
  }) async {
    final record = await journal.read();
    if (record == null) return AsrProfileTxResult.committed;
    if (!record.isV2 || record.profileId == null) {
      return AsrProfileTxResult.blocked;
    }
    if (!record.isDelete) return AsrProfileTxResult.blocked;
    final profileId = record.profileId!;
    final document = await profileStore.load();
    if (document.unsupportedSchema || document.corrupt) {
      return AsrProfileTxResult.blocked;
    }
    if (document.profileById(profileId) != null ||
        document.activeProfileId == profileId) {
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
    for (final store in secretStoresByProfile[profileId] ?? const <AsrSecretBundleStore>[]) {
      final deleted = await _deleteSecret(store, record.targetRef ?? profileId);
      if (!deleted) return AsrProfileTxResult.secretUnconfirmed;
    }
    final cleared = await journal.clear();
    if (!cleared) return AsrProfileTxResult.journalClearFailed;
    return AsrProfileTxResult.committed;
  }

  Future<bool> _deleteSecret(
    AsrSecretBundleStore store,
    String ref,
  ) async {
    if (store is AsrSecretBundleStoreDeletion) {
      return (store as AsrSecretBundleStoreDeletion).deleteWithResult();
    }
    await store.delete();
    return true;
  }
}
