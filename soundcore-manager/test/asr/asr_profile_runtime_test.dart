// AsrService profile runtime (schema 2) integration.
//
// Covers plan=none zero-network start, activeProfileId == null and missing
// credentials fail-closed behavior, Hub switching without network, and the
// journaled save/clear/delete transactions through the service API.
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late FakeAsrServer server;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('anker_profile_runtime_');
    AsrSecretSaveJournal.debugFileOverride = File(
      p.join(tempDir.path, 'asr_secret_save.json'),
    );
    server = await FakeAsrServer.start();
  });

  tearDown(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    await AsrProfileStore.debugDrainPendingWrites();
    await server.close();
    await tempDir.delete(recursive: true);
  });

  AsrProfileStore newStore() => AsrProfileStore(
    fileResolver: () async => File(p.join(tempDir.path, 'asr_profiles.json')),
    legacyFileResolver: () async =>
        File(p.join(tempDir.path, 'asr_settings.json')),
  );

  AsrService newService(
    AsrProfileStore store,
    AsrSecretBundleStore memory, {
    AsrSecretSaveJournal journal = const AsrSecretSaveJournal(),
  }) => AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    profileStore: store,
    profileTransaction: AsrProfileTransaction(
      profileStore: store,
      journal: journal,
    ),
    profileSecretStore: memory,
    pcmPort: 1,
    logSink: (_) {},
  );

  AsrProfile doubaoProfile(
    String id, {
    String? baseUrl,
    String? secretRef,
    String? verifiedAt,
  }) => AsrProfile(
    id: id,
    label: 'Doubao $id',
    provider: AsrProviderIds.doubaoStream,
    baseUrl: baseUrl ?? '',
    mode: AsrMode.stream,
    options: const <String, Object?>{
      'resourceId': 'volc.seedasr.sauc.duration',
      'authMode': 'appKey',
    },
    secretRef: secretRef ?? 'memory:$id',
    verifiedAt: verifiedAt,
  );

  test('plan=none profile with complete credentials starts ready with zero network', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(
      const AsrSecretBundle(appId: 'app-1', accessToken: 'token-1'),
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: 'p_doubao1',
        profiles: <AsrProfile>[
          doubaoProfile('p_doubao1', baseUrl: server.baseUrl),
        ],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);

    final loaded = await service.loadSettings();
    expect(
      loaded.enabled,
      isTrue,
      reason: 'active profile id is persisted selection',
    );
    expect(service.activeProfile?.id, 'p_doubao1');
    final availability = await service.probe();
    expect(availability.available, isTrue);
    expect(service.health.value, AsrServiceHealth.stopped);
    expect(
      server.requests,
      isEmpty,
      reason: 'plan=none probe must not touch network',
    );

    await service.setEnabled(true);
    expect(service.lastEnabledSaveFailed, isFalse);
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'plan=none start becomes ready without network',
    );
    expect(server.requests, isEmpty);

    await service.stop();
    expect(service.health.value, AsrServiceHealth.stopped);
    expect(server.requests, isEmpty);
    expect(
      (await store.load()).activeProfileId,
      'p_doubao1',
      reason: 'enabled write persists only the active profile id',
    );
  });

  test('injected refusing HttpClient observes zero connection attempts for plan=none and Off', () async {
    var openCalls = 0;
    await HttpOverrides.runZoned(() async {
      final store = newStore();
      final memory = MemoryAsrSecretBundleStore();
      await memory.write(
        const AsrSecretBundle(appId: 'app-zero', accessToken: 'token-zero'),
      );
      await store.save(
        AsrProfilesDocument(
          activeProfileId: 'p_zero001',
          profiles: <AsrProfile>[doubaoProfile('p_zero001')],
        ),
      );
      final service = newService(store, memory);
      addTearDown(service.dispose);
      await service.loadSettings();
      expect((await service.probe()).available, isTrue);
      await service.setEnabled(true);
      service.start();
      await waitUntil(() => service.health.value == AsrServiceHealth.ready);
      await service.stop();
      expect(service.profilesBlocked, isFalse);
    }, createHttpClient: (_) => _CountingHttpClient(() => openCalls++));
    expect(openCalls, 0, reason: 'plan=none start must not call HttpClient.openUrl');
  });

  test(
    'activeProfileId == null: probe/start/openLocal make zero network requests',
    () async {
      final store = newStore();
      final memory = MemoryAsrSecretBundleStore();
      await memory.write(const AsrSecretBundle(apiKey: 'sk-active-but-off'));
      await store.save(
        AsrProfilesDocument(
          profiles: <AsrProfile>[
            AsrProfile(
              id: 'p_openai1',
              label: 'OpenAI',
              provider: AsrProviderIds.openAi,
              baseUrl: server.baseUrl,
              model: 'gpt-transcribe',
              secretRef: 'memory:p_openai1',
            ),
          ],
        ),
      );
      final service = newService(store, memory);
      addTearDown(service.dispose);

      await service.loadSettings();
      expect(service.activeProfile, isNull);
      expect(service.health.value, AsrServiceHealth.unavailable);
      expect(service.healthDetail.value, isNotNull);

      final probe = await service.probe();
      expect(probe.available, isFalse);
      expect(
        server.requests,
        isEmpty,
        reason: 'activeProfileId == null: zero probe',
      );

      service.start();
      await waitUntil(
        () => service.health.value == AsrServiceHealth.unavailable,
        reason: 'start fails closed when off',
      );
      expect(
        server.requests,
        isEmpty,
        reason: 'activeProfileId == null: zero start',
      );

      final local = await service.openLocalTranscription();
      expect(local.isReady, isFalse);
      expect(server.requests, isEmpty);

      final status = await service.profileCredentialStatus(
        service.profilesDocument.profiles.single,
      );
      expect(status, AsrProfileCredentialStatus.complete);
      expect(
        server.requests,
        isEmpty,
        reason: 'credential status is local-only',
      );
      await service.stop();
    },
  );

  test('active profile with missing credentials: zero probe/network', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await store.save(
      AsrProfilesDocument(
        activeProfileId: 'p_openai1',
        profiles: <AsrProfile>[
          AsrProfile(
            id: 'p_openai1',
            label: 'OpenAI',
            provider: AsrProviderIds.openAi,
            baseUrl: server.baseUrl,
            model: 'gpt-transcribe',
            secretRef: 'memory:p_openai1',
          ),
        ],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);

    await service.loadSettings();
    expect(service.activeProfile?.id, 'p_openai1');
    final expected = lookupAppLocalizations(const Locale('zh'))
        .settingsAsrProfileCredentialMissing;
    final probe = await service.probe();
    expect(probe.available, isFalse);
    expect(service.health.value, AsrServiceHealth.unavailable);
    expect(service.healthDetail.value, expected);
    expect(server.requests, isEmpty, reason: 'missing credentials: zero probe');

    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.unavailable,
      reason: 'start fails closed on missing credentials',
    );
    expect(service.healthDetail.value, expected);
    expect(server.requests, isEmpty, reason: 'missing credentials: zero start');

    final testResult = await service.testProfile(
      service.profilesDocument.profiles.single,
    );
    expect(testResult.kind, AsrTranscriptionTestKind.keyUnavailable);
    expect(testResult.message, expected);
    expect(server.requests, isEmpty, reason: 'missing credentials: zero test');
    await service.stop();
  });

  test('setActiveProfile writes only the selection and never opens a network connection', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(
      const AsrSecretBundle(appId: 'app-1', accessToken: 'token-1'),
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: 'p_doubao1',
        profiles: <AsrProfile>[
          doubaoProfile('p_doubao1', baseUrl: server.baseUrl),
          doubaoProfile('p_doubao2', baseUrl: server.baseUrl),
        ],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.probe();
    service.start();
    await waitUntil(() => service.health.value == AsrServiceHealth.ready);

    final ok = await service.setActiveProfile('p_doubao2');
    expect(ok, isTrue);
    expect(service.activeProfile?.id, 'p_doubao2');
    expect((await store.load()).activeProfileId, 'p_doubao2');
    expect(server.requests, isEmpty);
    expect(
      service.health.value,
      AsrServiceHealth.ready,
      reason: 'switching while enabled restarts and stays ready for plan=none',
    );
    expect(
      server.requests,
      isEmpty,
      reason: 'plan=none profile switch still makes zero network requests',
    );

    final off = await service.setActiveProfile(null);
    expect(off, isTrue);
    expect(service.activeProfile, isNull);
    expect((await store.load()).activeProfileId, isNull);
    expect(server.requests, isEmpty);
    expect(service.health.value, AsrServiceHealth.unavailable);
  });

  test('save, verify, clear, and delete profile transactions hit scoped secret stores', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    final service = newService(store, memory);
    addTearDown(service.dispose);

    final profile = AsrProfile(
      id: 'p_saved01',
      label: 'Saved Doubao',
      provider: AsrProviderIds.doubaoStream,
      mode: AsrMode.stream,
      options: const <String, Object?>{
        'resourceId': 'volc.seedasr.sauc.duration',
        'authMode': 'appKey',
      },
    );
    final saved = await service.saveProfile(
      profile: profile,
      secretFields: const AsrSecretBundle(
        appId: 'app-saved',
        accessToken: 'token-saved',
      ),
    );
    expect(saved.ok, isTrue);
    expect(saved.profile?.secretRef, 'memory:p_saved01');
    expect(
      memory.value,
      const AsrSecretBundle(appId: 'app-saved', accessToken: 'token-saved'),
    );
    expect(await AsrSecretSaveJournal().exists(), isFalse);

    final marked = await service.markProfileVerified('p_saved01');
    expect(marked.ok, isTrue);
    expect(marked.profile?.hasVerifiedAt, isTrue);

    // Clear detaches the ref and deletes the scoped bundle.
    final cleared = await service.saveProfile(
      profile: marked.profile!,
      clearSecret: true,
    );
    expect(cleared.ok, isTrue);
    expect(cleared.profile?.secretRef, isNull);
    expect(cleared.profile?.hasVerifiedAt, isFalse);
    expect(memory.value, isNull);
    expect((await store.load()).profiles.single.secretRef, isNull);
    expect(await AsrSecretSaveJournal().exists(), isFalse);

    // A second active profile that is running is stopped and removed by
    // deleteProfile, including its scoped secret.
    final second = await service.saveProfile(
      profile: doubaoProfile('p_saved02', baseUrl: server.baseUrl),
      secretFields: const AsrSecretBundle(
        appId: 'app-2',
        accessToken: 'token-2',
      ),
    );
    expect(second.ok, isTrue);
    expect(memory.value?.appId, 'app-2');
    expect(await service.setActiveProfile('p_saved02'), isTrue);
    service.start();
    await waitUntil(() => service.health.value == AsrServiceHealth.ready);

    final deleted = await service.deleteProfile('p_saved02');
    expect(deleted.ok, isTrue);
    expect(deleted.document.activeProfileId, isNull);
    expect(deleted.document.profiles.map((p) => p.id), <String>['p_saved01']);
    expect(memory.value, isNull);
    expect(service.activeProfile, isNull);
    expect(service.health.value, isNot(AsrServiceHealth.ready));
    expect(await AsrSecretSaveJournal().exists(), isFalse);
    expect(server.requests, isEmpty);
  });

  test('journal clear failure stays actionable and retry resolves the marker', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    final service = newService(
      store,
      memory,
      journal: _FailOnceClearJournal(),
    );
    addTearDown(service.dispose);
    await service.loadSettings();

    final result = await service.saveProfile(
      profile: doubaoProfile('p_journal1'),
      secretFields: const AsrSecretBundle(
        appId: 'app-journal',
        accessToken: 'token-journal',
      ),
    );
    expect(result.ok, isFalse);
    expect(result.failure, AsrProfileSaveFailure.journalClearFailed);
    expect(result.document.profileById('p_journal1'), isNotNull);
    expect(service.profilesBlocked, isTrue);
    expect((await service.probe()).available, isFalse);
    expect(
      (await service.probe()).reason,
      contains(lookupAppLocalizations(const Locale('zh')).settingsAsrProfileBlocked),
    );

    final retry = await service.retryPendingProfileTransaction();
    expect(retry.ok, isTrue);
    expect(service.profilesBlocked, isFalse);
    expect(await AsrSecretSaveJournal().exists(), isFalse);
    expect(await service.setActiveProfile('p_journal1'), isTrue);
    final availability = await service.probe();
    expect(availability.available, isTrue, reason: availability.reason);
  });

  test('secret write failure blocks only until a credentialed re-save succeeds', () async {
    final store = newStore();
    final memory = _FailOnceBundleStore();
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();

    final profile = doubaoProfile('p_retry01');
    final failed = await service.saveProfile(
      profile: profile,
      secretFields: const AsrSecretBundle(
        appId: 'app-retry',
        accessToken: 'token-retry',
      ),
    );
    expect(failed.ok, isFalse);
    expect(failed.failure, AsrProfileSaveFailure.secretUnconfirmed);
    expect(service.profilesBlocked, isTrue);
    expect((await service.probe()).available, isFalse);

    final retried = await service.saveProfile(
      profile: profile,
      secretFields: const AsrSecretBundle(
        appId: 'app-retry',
        accessToken: 'token-retry',
      ),
    );
    expect(retried.ok, isTrue);
    expect(service.profilesBlocked, isFalse);
    expect(await AsrSecretSaveJournal().exists(), isFalse);
    expect(await service.setActiveProfile('p_retry01'), isTrue);
    final availability = await service.probe();
    expect(availability.available, isTrue, reason: availability.reason);
  });

  test('discardPendingProfileTransaction clears a blocked write marker', () async {
    final store = newStore();
    final memory = _AlwaysFailWriteStore();
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();

    final failed = await service.saveProfile(
      profile: doubaoProfile('p_discard1'),
      secretFields: const AsrSecretBundle(
        appId: 'app-discard',
        accessToken: 'token-discard',
      ),
    );
    expect(failed.ok, isFalse);
    expect(service.profilesBlocked, isTrue);
    expect(await AsrSecretSaveJournal().exists(), isTrue);

    final discarded = await service.discardPendingProfileTransaction();
    expect(discarded.ok, isTrue);
    expect(service.profilesBlocked, isFalse);
    expect(await AsrSecretSaveJournal().exists(), isFalse);
  });

  test('profile document round-trips through service store with unknown options preserved', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(const AsrSecretBundle(appId: 'a', accessToken: 't'));
    final weird = doubaoProfile('p_opts001').copyWith(
      options: const <String, Object?>{
        'resourceId': 'volc.seedasr.sauc.duration',
        'authMode': 'appKey',
        'future_unknown': <String, Object?>{'nested': 1},
      },
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: 'p_opts001',
        profiles: <AsrProfile>[weird],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);
    final doc = await service.loadProfiles();
    expect(doc.profiles.single.options['future_unknown'], <String, Object?>{
      'nested': 1,
    });
    final raw = jsonDecode(
      await File(p.join(tempDir.path, 'asr_profiles.json')).readAsString(),
    ) as Map;
    expect(raw['schema'], 2);
  });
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

class _FailOnceBundleStore implements AsrSecretBundleStore {
  final MemoryAsrSecretBundleStore _inner = MemoryAsrSecretBundleStore();
  bool _failedWrite = false;

  @override
  AsrSecretBackend get backend => _inner.backend;

  @override
  Future<bool> exists() => _inner.exists();

  @override
  Future<AsrSecretProbe> probe() => _inner.probe();

  @override
  Future<AsrSecretBundle?> read() => _inner.read();

  @override
  Future<bool> write(AsrSecretBundle bundle) async {
    if (!_failedWrite) {
      _failedWrite = true;
      return false;
    }
    return _inner.write(bundle);
  }

  @override
  Future<void> delete() => _inner.delete();
}

class _AlwaysFailWriteStore implements AsrSecretBundleStore {
  final MemoryAsrSecretBundleStore _inner = MemoryAsrSecretBundleStore();

  @override
  AsrSecretBackend get backend => _inner.backend;

  @override
  Future<bool> exists() => _inner.exists();

  @override
  Future<AsrSecretProbe> probe() => _inner.probe();

  @override
  Future<AsrSecretBundle?> read() => _inner.read();

  @override
  Future<bool> write(AsrSecretBundle bundle) async => false;

  @override
  Future<void> delete() => _inner.delete();
}


class _CountingHttpClient implements HttpClient {
  _CountingHttpClient(this.onOpen);

  final void Function() onOpen;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    onOpen();
    return Future<HttpClientRequest>.error(
      const SocketException('test network disabled'),
    );
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
