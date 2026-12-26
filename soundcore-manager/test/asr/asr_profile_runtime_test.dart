// AsrService profile runtime (schema 2) integration.
//
// Covers plan=none zero-network start, activeProfileId == null and missing
// credentials fail-closed behavior, Hub switching without network, and the
// journaled save/clear/delete transactions through the service API.
import 'dart:async';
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
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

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
    saveJournal: journal,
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

  test('clear marker recovery continues the save and preserves edits', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(const AsrSecretBundle(apiKey: 'sk-old-clear'));
    final original = AsrProfile(
      id: 'p_clearnone',
      label: 'OpenAI anon',
      provider: AsrProviderIds.openAi,
      baseUrl: server.baseUrl,
      model: 'gpt-transcribe',
      options: const <String, Object?>{'authMode': 'none'},
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: original.id,
        profiles: <AsrProfile>[original],
      ),
    );
    final journal = _FailOnceClearJournal();
    expect(
      await journal.markProfile(
        op: AsrSecretSaveRecord.opClear,
        profileId: original.id,
        targetRef: 'memory:p_clearnone',
      ),
      isTrue,
    );
    final service = newService(store, memory, journal: journal);
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.profilesBlocked, isTrue);

    final edited = original.copyWith(label: 'Edited label', timeoutMs: 23000);
    final saved = await service.saveProfile(profile: edited);
    expect(saved.ok, isTrue);
    expect(saved.profile?.label, 'Edited label');
    expect(saved.profile?.timeoutMs, 23000);
    expect(saved.profile?.secretRef, isNull);
    expect(service.profilesBlocked, isFalse);
    expect(await journal.exists(), isFalse);
    expect((await store.load()).profiles.single.label, 'Edited label');
  });

  test('new credentials roll forward the old clear target before writing', () async {
    final store = newStore();
    final inner = MemoryAsrSecretBundleStore();
    await inner.write(const AsrSecretBundle(apiKey: 'sk-old-target'));
    final recording = _RecordingBundleStore(inner);
    final existing = AsrProfile(
      id: 'p_roll0001',
      label: 'Doubao',
      provider: AsrProviderIds.doubaoStream,
      baseUrl: server.baseUrl,
      mode: AsrMode.stream,
      options: const <String, Object?>{
        'resourceId': 'volc.seedasr.sauc.duration',
        'authMode': 'appKey',
      },
      secretRef: null,
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: existing.id,
        profiles: <AsrProfile>[existing],
      ),
    );
    final journal = _FailOnceClearJournal();
    expect(
      await journal.markProfile(
        op: AsrSecretSaveRecord.opClear,
        profileId: existing.id,
        targetRef: 'memory:p_roll0001',
      ),
      isTrue,
    );
    final service = newService(store, recording, journal: journal);
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.profilesBlocked, isTrue);

    final saved = await service.saveProfile(
      profile: existing.copyWith(label: 'Rolled forward'),
      secretFields: const AsrSecretBundle(
        appId: 'app-new',
        accessToken: 'token-new',
      ),
    );
    expect(saved.ok, isTrue, reason: saved.message);
    expect(saved.profile?.secretRef, 'memory:p_roll0001');
    expect(saved.profile?.label, 'Rolled forward');
    expect(await journal.exists(), isFalse);
    expect(service.profilesBlocked, isFalse);
    final deleteIndex = recording.ops.indexOf('delete');
    final writeIndex = recording.ops.lastIndexOf('write');
    expect(deleteIndex, isNonNegative, reason: 'old target secret deleted');
    expect(writeIndex, isNonNegative, reason: 'new secret written');
    expect(
      deleteIndex,
      lessThan(writeIndex),
      reason: 'old target must be deleted before writing the new secret',
    );
    expect(
      await inner.read(),
      const AsrSecretBundle(appId: 'app-new', accessToken: 'token-new'),
    );
  });

  test('retry with no pending marker reports no pending save', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();
    final retried = await service.retryPendingProfileTransaction();
    expect(retried.ok, isTrue);
    expect(
      retried.message,
      lookupAppLocalizations(const Locale('zh')).settingsAsrProfileNoPending,
    );
  });

  test('blocked state allows disabling but rejects non-null profile switch', () async {
    final store = newStore();
    final memory = _AlwaysFailWriteStore(failWrites: false);
    await memory.write(
      const AsrSecretBundle(appId: 'app-a', accessToken: 'token-a'),
    );
    final active = doubaoProfile('p_blocked1', baseUrl: server.baseUrl);
    final other = doubaoProfile('p_blocked2', baseUrl: server.baseUrl);
    await store.save(
      AsrProfilesDocument(
        activeProfileId: active.id,
        profiles: <AsrProfile>[active, other],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();
    await service.probe();
    await service.setEnabled(true);
    expect(service.settings.enabled, isTrue);
    service.start();
    await waitUntil(
      () => service.health.value == AsrServiceHealth.ready,
      reason: 'profile service ready',
    );
    memory.failWrites = true;
    final failed = await service.saveProfile(
      profile: active,
      secretFields: const AsrSecretBundle(
        appId: 'app-a',
        accessToken: 'token-b',
      ),
    );
    expect(failed.ok, isFalse);
    expect(service.profilesBlocked, isTrue);

    expect(await service.setActiveProfile(other.id), isFalse);
    expect(service.activeProfile?.id, active.id);

    await service.setEnabled(false);
    expect(service.lastEnabledSaveFailed, isFalse);
    expect(service.settings.enabled, isFalse);
    expect((await store.load()).activeProfileId, active.id);
  });

  test('blocked legacy testTranscription returns blocked before any request', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    final journalFile = File(p.join(tempDir.path, 'asr_secret_save.json'));
    await journalFile.parent.create(recursive: true);
    await journalFile.writeAsString('{broken');
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();
    expect(service.profilesBlocked, isTrue);
    final result = await service.testTranscription(
      baseUrl: server.baseUrl,
      model: 'gpt-transcribe',
      language: 'zh',
      timeoutMs: 2000,
      apiKey: 'sk-test',
    );
    expect(result.kind, AsrTranscriptionTestKind.keyUnavailable);
    expect(
      result.message,
      lookupAppLocalizations(const Locale('zh')).settingsAsrProfileBlocked,
    );
    expect(server.requests, isEmpty);
  });

  test('legacy save is rejected while a v2 profile marker exists', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    final journal = AsrSecretSaveJournal();
    final journalFile = File(p.join(tempDir.path, 'asr_secret_save.json'));
    expect(
      await journal.markProfile(
        op: AsrSecretSaveRecord.opWrite,
        profileId: 'p_v2marker1',
        targetRef: 'memory:p_v2marker1',
      ),
      isTrue,
    );
    final before = await journalFile.readAsString();
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();
    final result = await service.applySettings(
      const AsrSettings(
        enabled: true,
        baseUrl: 'https://legacy.example',
        apiKeyRef: AsrSettings.apiKeyRefMemory,
        model: 'gpt-transcribe',
      ),
      apiKey: 'sk-legacy',
    );
    expect(result.ok, isFalse);
    expect(
      result.message,
      lookupAppLocalizations(const Locale('zh')).settingsAsrProfileBlocked,
    );
    expect(service.profilesBlocked, isTrue);
    expect(await journalFile.readAsString(), before);
  });

  test('removed provider profiles load fail-closed without crashing', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(const AsrSecretBundle(apiKey: 'key-legacy'));
    final profile = AsrProfile(
      id: 'p_legacy01',
      label: 'Legacy cloud',
      provider: 'dashscopeParaformer',
      model: 'paraformer-realtime-v2',
      secretRef: 'memory:p_legacy01',
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: profile.id,
        profiles: <AsrProfile>[profile],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();
    final l = lookupAppLocalizations(const Locale('zh'));
    expect(service.profilesDocument.profileById(profile.id), isNotNull);
    final availability = await service.probe();
    expect(availability.available, isFalse);
    expect(availability.reason, l.settingsAsrErrorNotConfigured);
    final local = await service.openLocalTranscription();
    expect(local.isReady, isFalse);
    final tested = await service.testProfile(profile);
    expect(tested.kind, AsrTranscriptionTestKind.invalidUrl);
    expect(tested.message, l.settingsAsrErrorNotConfigured);
    final saved = await service.saveProfile(
      profile: AsrProfile(
        id: 'p_legacy02',
        label: 'Legacy cloud 2',
        provider: 'dashscopeParaformer',
        model: 'paraformer-realtime-v2',
      ),
      secretFields: const AsrSecretBundle(apiKey: 'key-legacy2'),
    );
    expect(saved.ok, isFalse);
    expect(saved.failure, AsrProfileSaveFailure.invalidProfile);
    expect(saved.message, l.settingsAsrErrorNotConfigured);
  });

  test('openLocalTranscription and testProfile recheck epoch after awaits', () async {
    final store = newStore();
    final inner = MemoryAsrSecretBundleStore();
    await inner.write(
      const AsrSecretBundle(appId: 'app-epoch', accessToken: 'token-epoch'),
    );
    final gated = _GateBundleStore(inner);
    final profile = doubaoProfile('p_epoch001', baseUrl: server.baseUrl);
    await store.save(
      AsrProfilesDocument(
        activeProfileId: profile.id,
        profiles: <AsrProfile>[profile],
      ),
    );
    final service = newService(store, gated);
    addTearDown(service.dispose);
    await service.loadSettings();

    final localGate = Completer<void>();
    final localStarted = Completer<void>();
    gated.onRead = () {
      if (!localStarted.isCompleted) localStarted.complete();
    };
    gated.gate = localGate;
    final localFuture = service.openLocalTranscription();
    await localStarted.future.timeout(const Duration(seconds: 3));
    expect(await service.setActiveProfile(null), isTrue);
    localGate.complete();
    final local = await localFuture;
    expect(local.isReady, isFalse);

    // Restore active profile with a fresh cache miss for testProfile.
    await service.setActiveProfile(profile.id);
    final testGate = Completer<void>();
    final testStarted = Completer<void>();
    gated.onRead = () {
      if (!testStarted.isCompleted) testStarted.complete();
    };
    gated.gate = testGate;
    gated.clearCacheReadDone = false;
    final testFuture = service.testProfile(profile);
    await testStarted.future.timeout(const Duration(seconds: 3));
    expect(await service.setActiveProfile(null), isTrue);
    testGate.complete();
    final tested = await testFuture;
    expect(tested.kind, AsrTranscriptionTestKind.stale);
  });

  test('stream testProfile waits for ready and reports the streamed final', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(const AsrSecretBundle(apiKey: 'sk-stream-test'));
    final profile = AsrProfile(
      id: 'p_stream01',
      label: 'OpenAI stream',
      provider: AsrProviderIds.openAi,
      baseUrl: server.baseUrl,
      model: 'gpt-transcribe',
      mode: AsrMode.stream,
      options: const <String, Object?>{'fieldProfile': 'openai'},
      secretRef: 'memory:p_stream01',
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: profile.id,
        profiles: <AsrProfile>[profile],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();
    server.sendReadyOnStart = true;
    final result = await service.testProfile(profile);
    expect(result.isSuccess, isTrue, reason: result.message);
    expect(result.text, contains('收到'));
    expect(server.sawStreamRequest, isTrue);
    expect(server.streams, hasLength(1));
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

  test('setEnabled(false) preserves activeProfileId, keeps offline transcription ready, and survives reload', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(
      const AsrSecretBundle(appId: 'app-keep', accessToken: 'token-keep'),
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: 'p_keep001',
        autoTranscribe: true,
        profiles: <AsrProfile>[
          doubaoProfile('p_keep001', baseUrl: server.baseUrl),
        ],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);

    final loaded = await service.loadSettings();
    expect(loaded.enabled, isTrue);
    expect(service.activeProfile?.id, 'p_keep001');

    await service.setEnabled(false);
    expect(service.lastEnabledSaveFailed, isFalse);
    expect(service.activeProfile?.id, 'p_keep001');
    expect(service.profilesDocument.activeProfileId, 'p_keep001');
    expect(service.profilesDocument.autoTranscribe, isFalse);
    expect(service.settings.enabled, isFalse);
    await service.stop();
    expect(service.health.value, AsrServiceHealth.stopped);

    final local = await service.openLocalTranscription();
    expect(
      local.isReady,
      isTrue,
      reason: 'offline transcription remains usable when autoTranscribe is off',
    );

    final reloadedDoc = await store.load();
    expect(reloadedDoc.activeProfileId, 'p_keep001');
    expect(reloadedDoc.autoTranscribe, isFalse);

    final service2 = newService(store, memory);
    addTearDown(service2.dispose);
    final reloadedSettings = await service2.loadSettings();
    expect(reloadedSettings.enabled, isFalse);
    expect(service2.activeProfile?.id, 'p_keep001');
    expect(service2.profilesDocument.autoTranscribe, isFalse);
    expect((await service2.openLocalTranscription()).isReady, isTrue);
  });

  test('setActiveProfile(null) preserves autoTranscribe preference across Off -> Profile switch', () async {
    final store = newStore();
    final memory = MemoryAsrSecretBundleStore();
    await memory.write(
      const AsrSecretBundle(appId: 'app-mode', accessToken: 'token-mode'),
    );
    await store.save(
      AsrProfilesDocument(
        activeProfileId: 'p_mode001',
        autoTranscribe: true,
        profiles: <AsrProfile>[
          doubaoProfile('p_mode001', baseUrl: server.baseUrl),
        ],
      ),
    );
    final service = newService(store, memory);
    addTearDown(service.dispose);
    await service.loadSettings();

    expect(await service.setActiveProfile(null), isTrue);
    expect(service.activeProfile, isNull);
    expect(service.profilesDocument.autoTranscribe, isTrue);
    expect(service.settings.enabled, isFalse);
    final onDiskOff = await store.load();
    expect(onDiskOff.activeProfileId, isNull);
    expect(onDiskOff.autoTranscribe, isTrue);

    expect(await service.setActiveProfile('p_mode001'), isTrue);
    expect(service.activeProfile?.id, 'p_mode001');
    expect(service.profilesDocument.autoTranscribe, isTrue);
    expect(service.settings.enabled, isTrue);
  });

  test(
    'Item 3: scoped saveProfile probes existing keychain:<id> ref and falls back to file0600:<id> when Keychain returns -34018',
    () async {
      final appRoot = await installAppTestRoot('anker_keychain_fallback_');
      addTearDown(() => removeAppTestRoot(appRoot));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel(KeychainAsrSecretStore.channelName);
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'probe') {
          return const <String, Object?>{
            'available': false,
            'status': -34018,
            'reason': 'errSecMissingEntitlement',
          };
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final store = newStore();
      final existing = AsrProfile(
        id: 'p_kc_fb1',
        label: 'Keychain Fallback',
        provider: AsrProviderIds.openAi,
        baseUrl: server.baseUrl,
        model: 'gpt-transcribe',
        secretRef: AsrSecretRefs.keychain('p_kc_fb1'),
      );
      await store.save(
        AsrProfilesDocument(
          activeProfileId: existing.id,
          profiles: <AsrProfile>[existing],
        ),
      );

      // No profileSecretStore override so production resolve/probe path runs.
      final service = AsrService.forTesting(
        settingsLoader: () async => const AsrSettings(),
        settingsSaver: (_) async {},
        secretStore: MemoryAsrSecretStore(),
        profileStore: store,
        profileTransaction: AsrProfileTransaction(profileStore: store),
        pcmPort: 1,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final saved = await service.saveProfile(
        profile: existing,
        secretFields: const AsrSecretBundle(apiKey: 'sk-fallback-0600'),
      );
      expect(saved.ok, isTrue, reason: '${saved.failure} ${saved.message}');
      expect(
        saved.profile?.secretRef,
        AsrSecretRefs.file('p_kc_fb1'),
        reason: 'must fall back from keychain:<id> to file0600:<id>',
      );
      final persisted = await store.load();
      expect(
        persisted.profileById('p_kc_fb1')?.secretRef,
        AsrSecretRefs.file('p_kc_fb1'),
      );
      final fileStore = FileAsrSecretBundleStore(profileId: 'p_kc_fb1');
      expect((await fileStore.read())?.apiKey, 'sk-fallback-0600');
    },
  );

  test(
    'Item 17: markProfileVerified rejects when blocked/corrupt and configFailed without journal does not permanently stick _profileBlocked',
    () async {
      // 1) Transient configFailed without a durable journal must NOT stick
      //    profilesBlocked = true permanently; next saveProfile succeeds.
      final failingStore = _FailOnceSaveProfileStore(
        fileResolver: () async => File(p.join(tempDir.path, 'asr_profiles_cfg.json')),
        legacyFileResolver: () async =>
            File(p.join(tempDir.path, 'asr_settings_cfg.json')),
      );
      final memory = MemoryAsrSecretBundleStore();
      final service = newService(failingStore, memory);
      addTearDown(service.dispose);
      await service.loadSettings();

      final profile = doubaoProfile('p_cfgfail', baseUrl: server.baseUrl);
      final failed = await service.saveProfile(
        profile: profile,
        secretFields: const AsrSecretBundle(
          appId: 'app-cfg',
          accessToken: 'tok-cfg',
        ),
      );
      expect(failed.ok, isFalse);
      expect(failed.failure, AsrProfileSaveFailure.configFailed);
      expect(await AsrSecretSaveJournal().exists(), isFalse);
      expect(
        service.profilesBlocked,
        isFalse,
        reason: 'configFailed with no durable journal must not stick _profileBlocked',
      );

      final recovered = await service.saveProfile(
        profile: profile,
        secretFields: const AsrSecretBundle(
          appId: 'app-cfg',
          accessToken: 'tok-cfg',
        ),
      );
      expect(recovered.ok, isTrue, reason: '${recovered.failure} ${recovered.message}');

      // 2) When a durable journal IS stuck (profilesBlocked == true),
      //    markProfileVerified must reject instead of mutating profiles.
      final blockedStore = newStore();
      final blockedMemory = MemoryAsrSecretBundleStore();
      final blockedService = newService(
        blockedStore,
        blockedMemory,
        journal: _FailOnceClearJournal(),
      );
      addTearDown(blockedService.dispose);
      await blockedService.loadSettings();
      final stuck = await blockedService.saveProfile(
        profile: doubaoProfile('p_blk1'),
        secretFields: const AsrSecretBundle(appId: 'a', accessToken: 't'),
      );
      expect(stuck.failure, AsrProfileSaveFailure.journalClearFailed);
      expect(blockedService.profilesBlocked, isTrue);

      final verifiedWhileBlocked =
          await blockedService.markProfileVerified('p_blk1');
      expect(verifiedWhileBlocked.ok, isFalse);
      expect(verifiedWhileBlocked.failure, AsrProfileSaveFailure.blocked);
    },
  );
}

class _FailOnceSaveProfileStore extends AsrProfileStore {
  _FailOnceSaveProfileStore({
    required super.fileResolver,
    required super.legacyFileResolver,
  });

  bool _failedOnce = false;

  @override
  Future<bool> save(AsrProfilesDocument doc) async {
    if (!_failedOnce) {
      _failedOnce = true;
      return false;
    }
    return super.save(doc);
  }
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
  _AlwaysFailWriteStore({this.failWrites = true});

  final MemoryAsrSecretBundleStore _inner = MemoryAsrSecretBundleStore();
  bool failWrites;

  @override
  AsrSecretBackend get backend => _inner.backend;

  @override
  Future<bool> exists() => _inner.exists();

  @override
  Future<AsrSecretProbe> probe() => _inner.probe();

  @override
  Future<AsrSecretBundle?> read() => _inner.read();

  @override
  Future<bool> write(AsrSecretBundle bundle) async =>
      failWrites ? false : _inner.write(bundle);

  @override
  Future<void> delete() => _inner.delete();
}


class _RecordingBundleStore implements AsrSecretBundleStore {
  _RecordingBundleStore(this.inner);

  final MemoryAsrSecretBundleStore inner;
  final List<String> ops = <String>[];

  @override
  AsrSecretBackend get backend => inner.backend;

  @override
  Future<bool> exists() {
    ops.add('exists');
    return inner.exists();
  }

  @override
  Future<AsrSecretProbe> probe() => inner.probe();

  @override
  Future<AsrSecretBundle?> read() {
    ops.add('read');
    return inner.read();
  }

  @override
  Future<bool> write(AsrSecretBundle bundle) {
    ops.add('write');
    return inner.write(bundle);
  }

  @override
  Future<void> delete() {
    ops.add('delete');
    return inner.delete();
  }
}

class _GateBundleStore implements AsrSecretBundleStore {
  _GateBundleStore(this.inner);

  final MemoryAsrSecretBundleStore inner;
  Completer<void>? gate;
  void Function()? onRead;
  bool clearCacheReadDone = false;

  @override
  AsrSecretBackend get backend => inner.backend;

  @override
  Future<bool> exists() => inner.exists();

  @override
  Future<AsrSecretProbe> probe() => inner.probe();

  @override
  Future<AsrSecretBundle?> read() async {
    final readGate = gate;
    if (readGate != null) {
      onRead?.call();
      await readGate.future;
      gate = null;
      onRead = null;
    }
    return inner.read();
  }

  @override
  Future<bool> write(AsrSecretBundle bundle) => inner.write(bundle);

  @override
  Future<void> delete() => inner.delete();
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
