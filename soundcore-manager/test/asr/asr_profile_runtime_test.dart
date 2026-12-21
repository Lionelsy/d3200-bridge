// Track D D2: AsrService profile runtime (schema 2) integration.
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
    MemoryAsrSecretBundleStore memory,
  ) => AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    profileStore: store,
    profileTransaction: AsrProfileTransaction(profileStore: store),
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
      AsrServiceHealth.stopped,
      reason: 'running profile is stopped without connecting the new one',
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
