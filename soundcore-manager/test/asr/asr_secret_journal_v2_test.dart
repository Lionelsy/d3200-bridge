import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;

  setUpAll(() async {
    root = await installAppTestRoot('anker_journal_v2_');
  });

  tearDownAll(() async {
    await AsrProfileStore.debugDrainPendingWrites();
    await removeAppTestRoot(root);
  });

  File journalFile() =>
      File(p.join(root.root.path, AppPaths.appDirName, 'asr_secret_save.json'));
  File profilesFile() =>
      File(p.join(root.root.path, AppPaths.appDirName, 'asr_profiles.json'));

  Future<void> clean() async {
    for (final file in [
      journalFile(),
      File('${journalFile().path}.tmp'),
      profilesFile(),
      File('${profilesFile().path}.tmp'),
    ]) {
      if (await file.exists()) await file.delete();
    }
  }

  setUp(clean);
  tearDown(clean);

  AsrProfile writeProfile() => AsrProfile(
    id: 'p_abc12345',
    label: 'Doubao',
    provider: AsrProviderIds.doubaoStream,
    secretRef: 'keychain:p_abc12345',
  );

  group('journal v2 records', () {
    test('write record serializes exact v2 field order and round-trips', () async {
      final journal = AsrSecretSaveJournal();
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opWrite,
          profileId: 'p_abc12345',
          targetRef: 'keychain:p_abc12345',
        ),
        isTrue,
      );
      expect(
        await journalFile().readAsString(),
        '{"version":2,"op":"write","profileId":"p_abc12345","targetRef":"keychain:p_abc12345"}',
      );
      final record = await journal.read();
      expect(record, isNotNull);
      expect(record!.version, 2);
      expect(record.op, AsrSecretSaveRecord.opWrite);
      expect(record.profileId, 'p_abc12345');
      expect(record.targetRef, 'keychain:p_abc12345');
      expect(record.isWrite, isTrue);
      expect(await journal.exists(), isTrue);
      expect(await journal.clear(), isTrue);
      expect(await journal.read(), isNull);
    });

    test('clear and delete ops are recognized', () async {
      final journal = AsrSecretSaveJournal();
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opClear,
          profileId: 'p_abc12345',
          targetRef: 'file0600:p_abc12345',
        ),
        isTrue,
      );
      expect((await journal.read())!.op, AsrSecretSaveRecord.opClear);

      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: 'keychain:p_abc12345',
        ),
        isTrue,
      );
      final deleteRecord = await journal.read();
      expect(deleteRecord!.version, 2);
      expect(deleteRecord.op, AsrSecretSaveRecord.opDelete);
      expect(deleteRecord.isDelete, isTrue);
      expect(deleteRecord.profileId, 'p_abc12345');
      expect(deleteRecord.targetRef, 'keychain:p_abc12345');
      expect(
        await journalFile().readAsString(),
        contains('"op":"delete"'),
      );
    });

    test('rejects delete without valid profileId and invalid profile ids', () async {
      final journal = AsrSecretSaveJournal();
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: '',
          targetRef: 'x',
        ),
        isFalse,
      );
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opWrite,
          profileId: '../bad',
          targetRef: 'keychain:x',
        ),
        isFalse,
      );
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: null,
        ),
        isTrue,
      );
      expect(await journal.read(), isNotNull);
    });

    test('v1 journal format and exact serialization remain unchanged', () async {
      final journal = AsrSecretSaveJournal();
      expect(
        await journal.mark(
          op: AsrSecretSaveRecord.opWrite,
          targetRef: 'file0600',
        ),
        isTrue,
      );
      expect(
        await journalFile().readAsString(),
        '{"version":1,"op":"write","targetRef":"file0600"}',
      );
      final record = await journal.read();
      expect(record!.version, 1);
      expect(record.profileId, isNull);
      expect(record.isV2, isFalse);
      expect(record.targetRef, 'file0600');
    });

    test('malformed/unknown journal versions fail closed as unreadable', () async {
      final journal = AsrSecretSaveJournal();
      for (final raw in <String>[
        '{"version":1,"op":"delete","targetRef":"keychain"}',
        '{"version":2,"op":"write","profileId":"bad","targetRef":"x"}',
        '{"version":2,"op":"bogus","profileId":"p_abc12345","targetRef":"x"}',
        '{"version":3,"op":"write","profileId":"p_abc12345","targetRef":"x"}',
        '{"version":2,"op":"write","profileId":3,"targetRef":"x"}',
        '{"version":1,"op":"write","targetRef":7}',
        '{broken',
      ]) {
        await journalFile().writeAsString(raw);
        final record = await journal.read();
        expect(record, isNotNull, reason: raw);
        expect(record!.targetRef, isNull, reason: raw);
        expect(record.version, 1, reason: raw);
        expect(record.profileId, isNull, reason: raw);
      }
    });

    test('jsonEncode of v2 record omits legacy fields as expected', () {
      const record = AsrSecretSaveRecord(
        op: AsrSecretSaveRecord.opClear,
        profileId: 'p_abc12345',
        targetRef: 'keychain:p_abc12345',
        version: 2,
      );
      expect(jsonEncode(record.toJson()), contains('"version":2'));
      expect(jsonEncode(record.toJson()), contains('"profileId":"p_abc12345"'));
    });
  });

  group('profile secret transactions (write/clear/delete)', () {
    late MemoryAsrSecretBundleStore secretStore;

    setUp(() async {
      secretStore = MemoryAsrSecretBundleStore();
      await clean();
    });

    test('write commits marker -> config -> secret -> clear', () async {
      final store = AsrProfileStore();
      final tx = AsrProfileTransaction(profileStore: store);
      final document = AsrProfilesDocument(
        profiles: <AsrProfile>[
          AsrProfile(
            id: 'p_abc12345',
            label: 'Doubao',
            provider: AsrProviderIds.doubaoStream,
            secretRef: 'memory:p_abc12345',
          ),
        ],
      );
      final updated = document.profiles.single.copyWith(
        verifiedAt: '2026-12-21T10:00:00Z',
      );
      final result = await tx.saveProfile(
        document: document,
        updated: updated,
        bundle: const AsrSecretBundle(appId: 'a', accessToken: 't'),
        secretStore: secretStore,
      );
      expect(result, AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);
      expect(await secretStore.read(), const AsrSecretBundle(
        appId: 'a',
        accessToken: 't',
      ));
      final saved = await store.load();
      expect(saved.profiles.single.verifiedAt, '2026-12-21T10:00:00Z');
    });

    test('write crash before secret write leaves marker; recovery blocks', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      final document = AsrProfilesDocument(
        profiles: <AsrProfile>[
          AsrProfile(
            id: 'p_abc12345',
            label: 'Doubao',
            provider: AsrProviderIds.doubaoStream,
            secretRef: 'memory:p_abc12345',
          ),
        ],
      );
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opWrite,
          profileId: 'p_abc12345',
          targetRef: 'memory:p_abc12345',
        ),
        isTrue,
      );
      expect(await store.save(document), isTrue);
      final record = await journal.read();
      expect(record!.op, AsrSecretSaveRecord.opWrite);
      expect(record.profileId, 'p_abc12345');
      final tx = AsrProfileTransaction(profileStore: store);
      expect(await tx.recoverPending(), AsrProfileTxResult.blocked);
      expect(await journalFile().exists(), isTrue);
    });

    test('clear deletes scoped secret and never touches legacy ref', () async {
      final store = AsrProfileStore();
      final tx = AsrProfileTransaction(profileStore: store);
      await secretStore.write(const AsrSecretBundle(apiKey: 'sk-old'));
      final document = AsrProfilesDocument(
        profiles: <AsrProfile>[
          AsrProfile(
            id: 'p_abc12345',
            label: 'Doubao',
            provider: AsrProviderIds.doubaoStream,
            secretRef: 'memory:p_abc12345',
          ),
        ],
      );
      await store.save(document);
      final updated = document.profiles.single.copyWith(
        secretRef: null,
        verifiedAt: null,
      );
      final result = await tx.saveProfile(
        document: document,
        updated: updated,
        clearSecret: true,
        secretStore: secretStore,
      );
      expect(result, AsrProfileTxResult.committed);
      expect(await secretStore.read(), isNull);
      expect((await store.load()).profiles.single.secretRef, isNull);
      expect(await journalFile().exists(), isFalse);
    });

    test('delete transaction removes config/secret and clears marker', () async {
      final store = AsrProfileStore();
      await secretStore.write(const AsrSecretBundle(apiKey: 'sk-old'));
      final document = AsrProfilesDocument(
        activeProfileId: 'p_abc12345',
        profiles: <AsrProfile>[writeProfile()],
      );
      await store.save(document);

      final tx = AsrProfileTransaction(profileStore: store);
      final deleted = await tx.deleteProfile(
        document: document,
        profileId: 'p_abc12345',
        secretStores: <AsrSecretBundleStore>[secretStore],
      );
      expect(deleted, AsrProfileTxResult.committed);
      final loaded = await store.load();
      expect(loaded.profiles, isEmpty);
      expect(loaded.activeProfileId, isNull);
      expect(await secretStore.read(), isNull);
      expect(await journalFile().exists(), isFalse);
    });

    test('delete marker after config removal rolls forward secret deletion', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      await store.save(AsrProfilesDocument());
      await secretStore.write(const AsrSecretBundle(apiKey: 'sk-orphan'));
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: 'memory:p_abc12345',
        ),
        isTrue,
      );
      final tx = AsrProfileTransaction(profileStore: store);
      final result = await tx.recoverPending(
        secretStoresByProfile: <String, List<AsrSecretBundleStore>>{
          'p_abc12345': <AsrSecretBundleStore>[secretStore],
        },
      );
      expect(result, AsrProfileTxResult.committed);
      expect(await secretStore.read(), isNull);
      expect(await journalFile().exists(), isFalse);
    });

    test('delete marker with profile still active removes it on recovery', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      await store.save(
        AsrProfilesDocument(
          activeProfileId: 'p_abc12345',
          profiles: <AsrProfile>[writeProfile()],
        ),
      );
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: 'keychain:p_abc12345',
        ),
        isTrue,
      );
      final tx = AsrProfileTransaction(profileStore: store);
      expect(
        await tx.recoverPending(
          secretStoresByProfile: <String, List<AsrSecretBundleStore>>{
            'p_abc12345': <AsrSecretBundleStore>[secretStore],
          },
        ),
        AsrProfileTxResult.committed,
      );
      expect(await secretStore.read(), isNull);
      final loaded = await store.load();
      expect(loaded.profiles, isEmpty);
      expect(loaded.activeProfileId, isNull);
    });

    test('v1 marker stays blocked and is not rewritten by recovery', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      await journal.mark(op: AsrSecretSaveRecord.opWrite, targetRef: 'file0600');
      final before = await journalFile().readAsString();
      final tx = AsrProfileTransaction(profileStore: store);
      expect(await tx.recoverPending(), AsrProfileTxResult.blocked);
      expect(await journalFile().readAsString(), before);
    });

    test('clear crash before config write rolls back marker and keeps secret', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      await secretStore.write(const AsrSecretBundle(apiKey: 'sk-keep'));
      await store.save(
        AsrProfilesDocument(
          activeProfileId: 'p_abc12345',
          profiles: <AsrProfile>[
            writeProfile().copyWith(secretRef: 'memory:p_abc12345'),
          ],
        ),
      );
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opClear,
          profileId: 'p_abc12345',
          targetRef: 'memory:p_abc12345',
        ),
        isTrue,
      );
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);
      expect(await tx.recoverPending(), AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);
      expect(await secretStore.read(), const AsrSecretBundle(apiKey: 'sk-keep'));
      expect((await store.load()).profiles.single.secretRef, 'memory:p_abc12345');
    });

    test('clear crash after config write deletes secret and clears marker', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      await secretStore.write(const AsrSecretBundle(apiKey: 'sk-delete'));
      await store.save(
        AsrProfilesDocument(
          profiles: <AsrProfile>[
            writeProfile().copyWith(secretRef: null),
          ],
        ),
      );
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opClear,
          profileId: 'p_abc12345',
          targetRef: 'memory:p_abc12345',
        ),
        isTrue,
      );
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);
      expect(
        await tx.recoverPending(
          secretStoreResolver: (_, _) => secretStore,
        ),
        AsrProfileTxResult.committed,
      );
      expect(await secretStore.read(), isNull);
      expect(await journalFile().exists(), isFalse);
    });

    test('journal clear failure keeps marker and a re-save with credentials resolves it', () async {
      final store = AsrProfileStore();
      final journal = _FailOnceClearJournal();
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);
      final document = AsrProfilesDocument(
        profiles: <AsrProfile>[writeProfile()],
      );
      final first = await tx.saveProfile(
        document: document,
        updated: document.profiles.single,
        bundle: const AsrSecretBundle(apiKey: 'sk-first'),
        secretStore: secretStore,
      );
      expect(first, AsrProfileTxResult.journalClearFailed);
      expect(await journalFile().exists(), isTrue);
      expect((await journal.read())!.op, AsrSecretSaveRecord.opWrite);
      expect(await secretStore.read(), const AsrSecretBundle(apiKey: 'sk-first'));
      expect((await store.load()).profiles.single.secretRef, 'keychain:p_abc12345');

      final retried = await tx.saveProfile(
        document: await store.load(),
        updated: (await store.load()).profiles.single,
        bundle: const AsrSecretBundle(apiKey: 'sk-second'),
        secretStore: secretStore,
      );
      expect(retried, AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);
      expect(await secretStore.read(), const AsrSecretBundle(apiKey: 'sk-second'));
    });

    test('write secret failure can be retried with credentials or discarded', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);
      final document = AsrProfilesDocument(
        profiles: <AsrProfile>[writeProfile()],
      );
      final failed = await tx.saveProfile(
        document: document,
        updated: document.profiles.single,
        bundle: const AsrSecretBundle(apiKey: 'sk-retry'),
        secretStore: _FailingBundleStore(),
      );
      expect(failed, AsrProfileTxResult.secretUnconfirmed);
      expect(await journalFile().exists(), isTrue);

      final retried = await tx.saveProfile(
        document: await store.load(),
        updated: (await store.load()).profiles.single,
        bundle: const AsrSecretBundle(apiKey: 'sk-retry'),
        secretStore: secretStore,
      );
      expect(retried, AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);
      expect(await secretStore.read(), const AsrSecretBundle(apiKey: 'sk-retry'));

      // A fresh write marker with no readable bundle can still be discarded
      // (rollback) instead of locking the profile.
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opWrite,
          profileId: 'p_abc12345',
          targetRef: 'memory:p_abc12345',
        ),
        isTrue,
      );
      expect(await tx.discardPending(), AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);
    });

    test('delete recovery retries deletion until the target is confirmed gone', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      final failing = _FailingDeleteStore(secretStore);
      await secretStore.write(const AsrSecretBundle(apiKey: 'sk-orphan'));
      await store.save(AsrProfilesDocument());
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: 'memory:p_abc12345',
        ),
        isTrue,
      );
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);
      expect(
        await tx.recoverPending(
          secretStoreResolver: (_, _) => failing,
        ),
        AsrProfileTxResult.secretUnconfirmed,
      );
      expect(await journalFile().exists(), isTrue);
      expect(await secretStore.read(), isNotNull);

      failing.failDelete = false;
      expect(
        await tx.recoverPending(
          secretStoreResolver: (_, _) => failing,
        ),
        AsrProfileTxResult.committed,
      );
      expect(await secretStore.read(), isNull);
      expect(await journalFile().exists(), isFalse);
    });

    test('discardPending clears v1, corrupt, and mismatched markers', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);

      expect(
        await journal.mark(
          op: AsrSecretSaveRecord.opWrite,
          targetRef: 'file0600',
        ),
        isTrue,
      );
      expect(await tx.discardPending(), AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);

      await journalFile().parent.create(recursive: true);
      await journalFile().writeAsString('{broken');
      expect(await tx.discardPending(), AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);

      for (final op in <String>[
        AsrSecretSaveRecord.opDelete,
        AsrSecretSaveRecord.opClear,
      ]) {
        expect(
          await journal.markProfile(
            op: op,
            profileId: 'p_abc12345',
            targetRef: 'memory:p_other123',
          ),
          isTrue,
        );
        expect(await tx.discardPending(), AsrProfileTxResult.committed);
        expect(await journalFile().exists(), isFalse);
      }
    });

    test('discardPending clears journal even when delete/clear secret fails or has no store', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);
      final failing = _FailingDeleteStore(secretStore)..failDelete = true;
      await secretStore.write(const AsrSecretBundle(apiKey: 'sk-stuck'));

      // Delete marker with failing secret store.
      await store.save(AsrProfilesDocument());
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: 'memory:p_abc12345',
        ),
        isTrue,
      );
      expect(
        await tx.recoverPending(secretStoreResolver: (_, _) => failing),
        AsrProfileTxResult.secretUnconfirmed,
      );
      expect(await journalFile().exists(), isTrue);

      expect(
        await tx.discardPending(secretStoreResolver: (_, _) => failing),
        AsrProfileTxResult.committed,
      );
      expect(await journalFile().exists(), isFalse);

      // Clear marker with no secret store resolved (stores.isEmpty -> secretUnconfirmed).
      await store.save(
        AsrProfilesDocument(
          profiles: <AsrProfile>[writeProfile().copyWith(secretRef: null)],
        ),
      );
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opClear,
          profileId: 'p_abc12345',
          targetRef: 'file0600:p_abc12345',
        ),
        isTrue,
      );
      expect(await tx.discardPending(), AsrProfileTxResult.committed);
      expect(await journalFile().exists(), isFalse);
    });

    test('recoverPending treats Keychain -34018 missing entitlement as non-blocking', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      final tx = AsrProfileTransaction(profileStore: store, journal: journal);
      await store.save(AsrProfilesDocument());
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: 'keychain:p_abc12345',
        ),
        isTrue,
      );

      final missingEntitlementStore = _KeychainFailingDeleteStore(
        probeStatus: -34018,
      );
      expect(
        await tx.recoverPending(
          secretStoreResolver: (_, _) => missingEntitlementStore,
        ),
        AsrProfileTxResult.committed,
      );
      expect(await journalFile().exists(), isFalse);

      // Non-entitlement Keychain failures (for example locked keychain -25308)
      // stay unconfirmed during recoverPending, but explicit discard still clears.
      expect(
        await journal.markProfile(
          op: AsrSecretSaveRecord.opDelete,
          profileId: 'p_abc12345',
          targetRef: 'keychain:p_abc12345',
        ),
        isTrue,
      );
      final lockedStore = _KeychainFailingDeleteStore(probeStatus: -25308);
      expect(
        await tx.recoverPending(secretStoreResolver: (_, _) => lockedStore),
        AsrProfileTxResult.secretUnconfirmed,
      );
      expect(await journalFile().exists(), isTrue);
      expect(
        await tx.discardPending(secretStoreResolver: (_, _) => lockedStore),
        AsrProfileTxResult.committed,
      );
      expect(await journalFile().exists(), isFalse);
    });

    test('write failure to secret keeps marker and does not clear it', () async {
      final store = AsrProfileStore();
      final journal = AsrSecretSaveJournal();
      final failing = _FailingBundleStore();
      final tx = AsrProfileTransaction(profileStore: store);
      final document = AsrProfilesDocument(
        profiles: <AsrProfile>[
          AsrProfile(
            id: 'p_abc12345',
            label: 'x',
            provider: AsrProviderIds.openAi,
            secretRef: 'memory:p_abc12345',
          ),
        ],
      );
      final result = await tx.saveProfile(
        document: document,
        updated: document.profiles.single,
        bundle: const AsrSecretBundle(apiKey: 'sk-1'),
        secretStore: failing,
      );
      expect(result, AsrProfileTxResult.secretUnconfirmed);
      expect(await journalFile().exists(), isTrue);
      expect((await journal.read())!.op, AsrSecretSaveRecord.opWrite);
    });
  });
}

class _FailingBundleStore implements AsrSecretBundleStore {
  @override
  AsrSecretBackend get backend => AsrSecretBackend.memory;
  @override
  Future<bool> exists() async => false;
  @override
  Future<AsrSecretProbe> probe() async => const AsrSecretProbe.available();
  @override
  Future<AsrSecretBundle?> read() async => null;
  @override
  Future<bool> write(AsrSecretBundle bundle) async => false;
  @override
  Future<void> delete() async {}
}


class _FailOnceClearJournal extends AsrSecretSaveJournal {
  bool _failed = false;

  @override
  Future<bool> clear() async {
    if (!_failed) {
      _failed = true;
      return false;
    }
    return super.clear();
  }
}

class _FailingDeleteStore
    implements AsrSecretBundleStore, AsrSecretBundleStoreDeletion {
  _FailingDeleteStore(this.inner);

  final MemoryAsrSecretBundleStore inner;
  bool failDelete = true;

  @override
  AsrSecretBackend get backend => inner.backend;

  @override
  Future<bool> exists() => inner.exists();

  @override
  Future<AsrSecretProbe> probe() => inner.probe();

  @override
  Future<AsrSecretBundle?> read() => inner.read();

  @override
  Future<bool> write(AsrSecretBundle bundle) => inner.write(bundle);

  @override
  Future<void> delete() async {
    if (failDelete) throw StateError('delete failed');
    await inner.delete();
  }

  @override
  Future<bool> deleteWithResult() async {
    if (failDelete) return false;
    await inner.delete();
    return true;
  }
}

class _KeychainFailingDeleteStore
    implements AsrSecretBundleStore, AsrSecretBundleStoreDeletion {
  _KeychainFailingDeleteStore({required this.probeStatus});

  final int probeStatus;

  @override
  AsrSecretBackend get backend => AsrSecretBackend.keychain;

  @override
  Future<bool> exists() async => false;

  @override
  Future<AsrSecretProbe> probe() async => AsrSecretProbe.unavailable(
    'keychain error $probeStatus',
    status: probeStatus,
  );

  @override
  Future<AsrSecretBundle?> read() async => null;

  @override
  Future<bool> write(AsrSecretBundle bundle) async => false;

  @override
  Future<void> delete() async {}

  @override
  Future<bool> deleteWithResult() async => false;
}
