import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;

  setUpAll(() async {
    root = await installAppTestRoot('anker_profile_store_');
  });

  tearDownAll(() async {
    await AsrProfileStore.debugDrainPendingWrites();
    await removeAppTestRoot(root);
  });

  setUp(() async {
    final files = <String>[
      'asr_profiles.json',
      'asr_profiles.json.tmp',
      'asr_profiles.json.corrupt',
      'asr_settings.json',
    ];
    for (final name in files) {
      final file = File(p.join(root.root.path, AppPaths.appDirName, name));
      if (await file.exists()) await file.delete();
    }
  });

  File profilesFile() =>
      File(p.join(root.root.path, AppPaths.appDirName, 'asr_profiles.json'));

  test('schema 2 round-trip preserves unknown option keys and all fields', () async {
    final store = AsrProfileStore();
    final profile = AsrProfile(
      id: 'p_k7m2q9x4',
      label: ' 豆包流式 ',
      provider: AsrProviderIds.doubaoStream,
      baseUrl: ' https://example.test ',
      model: ' model-a ',
      language: ' zh-CN ',
      mode: AsrMode.stream,
      chunkSeconds: 9,
      timeoutMs: 22000,
      options: const <String, Object?>{
        'resourceId': 'volc.seedasr.sauc.duration',
        'authMode': 'appKey',
        'futureFlag': true,
        'nested': <String, Object?>{'k': 1},
      },
      secretRef: 'keychain:p_k7m2q9x4',
      verifiedAt: '2026-12-21T10:00:00Z',
    );
    final document = AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    );

    expect(await store.save(document), isTrue);
    final raw = jsonDecode(await profilesFile().readAsString()) as Map;
    expect(raw['schema'], 2);
    expect(raw['activeProfileId'], 'p_k7m2q9x4');
    expect((raw['profiles'] as List).single['options'], contains('futureFlag'));

    final loaded = await store.load();
    expect(loaded.corrupt, isFalse);
    expect(loaded.unsupportedSchema, isFalse);
    expect(loaded.activeProfileId, 'p_k7m2q9x4');
    expect(loaded.profiles, hasLength(1));
    final roundTrip = loaded.profiles.single;
    expect(roundTrip.id, profile.id);
    expect(roundTrip.label, '豆包流式');
    expect(roundTrip.provider, AsrProviderIds.doubaoStream);
    expect(roundTrip.baseUrl, 'https://example.test');
    expect(roundTrip.model, 'model-a');
    expect(roundTrip.language, 'zh-CN');
    expect(roundTrip.mode, AsrMode.stream);
    expect(roundTrip.chunkSeconds, 9);
    expect(roundTrip.timeoutMs, 22000);
    expect(roundTrip.options, profile.options);
    expect(roundTrip.options['futureFlag'], true);
    expect(roundTrip.secretRef, 'keychain:p_k7m2q9x4');
    expect(roundTrip.verifiedAt, '2026-12-21T10:00:00Z');
  });

  test('schema >= 3 fails closed without parsing or rewriting', () async {
    final store = AsrProfileStore();
    const newer = '{"schema":3,"activeProfileId":"p_new1",'
        '"profiles":[{"id":"p_new1","provider":"doubaoStream","label":"x"}]}';
    await profilesFile().writeAsString(newer);

    final loaded = await store.load();
    expect(loaded.unsupportedSchema, isTrue);
    expect(loaded.corrupt, isFalse);
    expect(loaded.profiles, isEmpty);
    expect(loaded.activeProfileId, isNull);
    expect(await profilesFile().readAsString(), newer);

    final result = await store.save(
      AsrProfilesDocument(
        profiles: <AsrProfile>[
          AsrProfile(id: 'p_abc12345', label: 'x', provider: 'openAi'),
        ],
      ),
    );
    expect(result, isFalse);
    expect(await profilesFile().readAsString(), newer);
  });

  test('corrupt file falls back without rewrite; first save backs up .corrupt', () async {
    final store = AsrProfileStore();
    const broken = '{"schema":2,"profiles":[';
    await profilesFile().writeAsString(broken);

    final loaded = await store.load();
    expect(loaded.corrupt, isTrue);
    expect(loaded.unsupportedSchema, isFalse);
    expect(loaded.profiles, isEmpty);
    expect(await profilesFile().readAsString(), broken);
    final backup = File('${profilesFile().path}.corrupt');
    expect(await backup.exists(), isFalse);

    final written = await store.save(
      AsrProfilesDocument(
        activeProfileId: 'p_abc12345',
        profiles: <AsrProfile>[
          AsrProfile(
            id: 'p_abc12345',
            label: 'OpenAI',
            provider: AsrProviderIds.openAi,
            secretRef: 'keychain:p_abc12345',
          ),
        ],
      ),
    );
    expect(written, isTrue);
    expect(await backup.readAsString(), broken);
    final reloaded = await store.load();
    expect(reloaded.corrupt, isFalse);
    expect(reloaded.profiles.single.id, 'p_abc12345');
  });

  test('invalid enum and malformed entries are corrupt fail-closed', () async {
    final store = AsrProfileStore();
    const badMode = '{"schema":2,"profiles":['
        '{"id":"p_abc12345","provider":"openAi","mode":"bogus"}]}';
    await profilesFile().writeAsString(badMode);
    final loaded = await store.load();
    expect(loaded.corrupt, isTrue);
    expect(await profilesFile().readAsString(), badMode);

    const duplicate = '{"schema":2,"profiles":['
        '{"id":"p_abc12345","provider":"openAi"},'
        '{"id":"p_abc12345","provider":"inference"}]}';
    await profilesFile().writeAsString(duplicate);
    expect((await store.load()).corrupt, isTrue);
  });

  test('dangling activeProfileId resolves to off without discarding profiles', () async {
    final store = AsrProfileStore();
    await profilesFile().writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 2,
        'activeProfileId': 'p_missing',
        'profiles': <Object?>[
          <String, Object?>{
            'id': 'p_abc12345',
            'provider': 'openAi',
            'label': 'OpenAI',
          },
        ],
      }),
    );
    final loaded = await store.load();
    expect(loaded.corrupt, isFalse);
    expect(loaded.activeProfileId, isNull);
    expect(loaded.profiles.single.id, 'p_abc12345');
  });

  test('profile copyWith can clear nullable secretRef/verifiedAt', () {
    final profile = AsrProfile(
      id: 'p_abc12345',
      label: 'x',
      provider: 'openAi',
      secretRef: 'keychain:p_abc12345',
      verifiedAt: '2026-12-21T10:00:00Z',
    );
    final cleared = profile.copyWith(secretRef: null, verifiedAt: null);
    expect(cleared.secretRef, isNull);
    expect(cleared.verifiedAt, isNull);
    expect(profile.secretRef, 'keychain:p_abc12345');
  });

  test('generated profile ids are p_ + 8 lowercase base32 chars and avoid collisions', () {
    final generated = AsrProfileStoreLimits.generateProfileId();
    expect(RegExp(r'^p_[a-z2-7]{8}$').hasMatch(generated), isTrue,
        reason: 'base32 alphabet is a-z2-7');
    final store = AsrProfileStore(profileIdGenerator: () => 'p_abc12345');
    final doc = AsrProfilesDocument(
      profiles: <AsrProfile>[
        AsrProfile(id: 'p_abc12345', label: 'x', provider: 'openAi'),
      ],
    );
    expect(store.generateProfileId(doc), isNot('p_abc12345'));
  });

  test('secret ref parsing rejects malformed and unknown refs', () {
    expect(AsrSecretRefs.parseScoped('keychain:p_abc12345')?.backend, 'keychain');
    expect(AsrSecretRefs.parseScoped('file0600:p_abc12345')?.profileId,
        'p_abc12345');
    expect(AsrSecretRefs.parseScoped('memory:p_abc12345')?.backend, 'memory');
    expect(AsrSecretRefs.parseScoped('legacy-keychain'), isNull);
    expect(AsrSecretRefs.parseScoped('legacy-file0600'), isNull);
    expect(AsrSecretRefs.parseScoped('keychain:../../etc'), isNull);
    expect(AsrSecretRefs.parseScoped('keychain:'), isNull);
    expect(AsrSecretRefs.isLegacy('legacy-keychain'), isTrue);
    expect(AsrSecretRefs.isLegacy('legacy-file0600'), isTrue);
  });

  test('autoTranscribe persists independently of activeProfileId and stays v2 compatible', () async {
    final store = AsrProfileStore();
    final profile = AsrProfile(
      id: 'p_auto0001',
      label: 'OpenAI',
      provider: AsrProviderIds.openAi,
      baseUrl: 'https://api.openai.com',
      model: 'gpt-4o-mini-transcribe',
      secretRef: 'keychain:p_auto0001',
    );

    // 1. Backward compatibility: v2 JSON without `autoTranscribe` defaults to
    //    `activeProfileId != null`.
    await profilesFile().writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 2,
        'activeProfileId': profile.id,
        'profiles': <Object?>[profile.toJson()],
      }),
    );
    final legacyActive = await store.load();
    expect(legacyActive.corrupt, isFalse);
    expect(legacyActive.activeProfileId, profile.id);
    expect(legacyActive.autoTranscribe, isTrue);

    await profilesFile().writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 2,
        'activeProfileId': null,
        'profiles': <Object?>[profile.toJson()],
      }),
    );
    final legacyOff = await store.load();
    expect(legacyOff.corrupt, isFalse);
    expect(legacyOff.activeProfileId, isNull);
    expect(legacyOff.autoTranscribe, isFalse);

    // 2. Active profile with autoTranscribe == false round-trips cleanly.
    final manualOnly = AsrProfilesDocument(
      activeProfileId: profile.id,
      autoTranscribe: false,
      profiles: <AsrProfile>[profile],
    );
    expect(await store.save(manualOnly), isTrue);
    final rawManual = jsonDecode(await profilesFile().readAsString()) as Map;
    expect(rawManual['activeProfileId'], profile.id);
    expect(rawManual['autoTranscribe'], isFalse);
    final loadedManual = await store.load();
    expect(loadedManual.activeProfileId, profile.id);
    expect(loadedManual.autoTranscribe, isFalse);

    // 3. Mode Off (activeProfileId == null) preserves autoTranscribe == true.
    final offPreservingIntent = manualOnly.copyWith(
      clearActiveProfileId: true,
      autoTranscribe: true,
    );
    expect(await store.save(offPreservingIntent), isTrue);
    final loadedOff = await store.load();
    expect(loadedOff.activeProfileId, isNull);
    expect(loadedOff.autoTranscribe, isTrue);

    // 4. Wrong-typed autoTranscribe fails closed as corrupt.
    await profilesFile().writeAsString(
      jsonEncode(<String, Object?>{
        'schema': 2,
        'activeProfileId': profile.id,
        'autoTranscribe': 'yes',
        'profiles': <Object?>[profile.toJson()],
      }),
    );
    expect((await store.load()).corrupt, isTrue);
  });
}
