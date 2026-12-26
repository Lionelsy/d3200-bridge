import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;

  setUpAll(() async {
    root = await installAppTestRoot('anker_profile_migration_');
  });

  tearDownAll(() async {
    await AsrProfileStore.debugDrainPendingWrites();
    await removeAppTestRoot(root);
  });

  String pathOf(String name) =>
      p.join(root.root.path, AppPaths.appDirName, name);

  File legacyFile() => File(pathOf('asr_settings.json'));
  File profilesFile() => File(pathOf('asr_profiles.json'));
  File journalFile() => File(pathOf('asr_secret_save.json'));

  Future<void> clean() async {
    for (final file in [
      legacyFile(),
      profilesFile(),
      File('${profilesFile().path}.tmp'),
      File('${profilesFile().path}.corrupt'),
      journalFile(),
      File(pathOf('asr_api_key')),
    ]) {
      if (await file.exists()) await file.delete();
    }
  }

  setUp(() async {
    await legacyFile().parent.create(recursive: true);
    await clean();
  });
  tearDown(clean);

  Map<String, Object?> legacyJson({
    bool enabled = true,
    String baseUrl = 'https://legacy.example',
    String? apiKeyRef = 'keychain',
    String model = 'legacy-model',
    String language = 'zh',
    String mode = 'stream',
    String protocol = 'openai',
    int chunkSeconds = 7,
    int timeoutMs = 21000,
  }) {
    final map = <String, Object?>{
      'baseUrl': baseUrl,
      'model': model,
      'language': language,
      'mode': mode,
      'protocol': protocol,
      'chunkSeconds': chunkSeconds,
      'timeoutMs': timeoutMs,
    };
    if (enabled) map['enabled'] = true;
    if (apiKeyRef != null) map['apiKeyRef'] = apiKeyRef;
    return map;
  }

  test('migrates enabled OpenAI keychain config to exactly one p_legacy001', () async {
    final legacyBytes = utf8.encode(
      const JsonEncoder.withIndent('  ').convert(legacyJson()),
    );
    await legacyFile().writeAsBytes(legacyBytes);
    final store = AsrProfileStore();

    final first = await store.load();
    expect(first.migratedLegacy, isTrue);
    expect(first.corrupt, isFalse);
    expect(first.unsupportedSchema, isFalse);
    expect(first.profiles, hasLength(1));
    final profile = first.profiles.single;
    expect(profile.id, 'p_legacy001');
    expect(profile.provider, AsrProviderIds.openAi);
    expect(profile.baseUrl, 'https://legacy.example');
    expect(profile.model, 'legacy-model');
    expect(profile.language, 'zh');
    expect(profile.mode, AsrMode.stream);
    expect(profile.chunkSeconds, 7);
    expect(profile.timeoutMs, 21000);
    expect(profile.secretRef, AsrSecretRefs.legacyKeychain);
    expect(first.activeProfileId, 'p_legacy001');

    // Legacy bytes (including formatting) are never rewritten or deleted.
    expect(await legacyFile().readAsBytes(), legacyBytes);
    expect(await profilesFile().exists(), isTrue);
    final saved = jsonDecode(await profilesFile().readAsString()) as Map;
    expect(saved['schema'], 2);
    expect(saved['activeProfileId'], 'p_legacy001');
    expect((saved['profiles'] as List), hasLength(1));

    // Second load reads the new file and does not migrate again.
    final second = await store.load();
    expect(second.migratedLegacy, isFalse);
    expect(second.profiles, hasLength(1));
    expect(second.profiles.single.id, 'p_legacy001');
    expect(await legacyFile().readAsBytes(), legacyBytes);
  });

  test('maps disabled flag with valid baseUrl to activeProfileId and autoTranscribe false', () async {
    await legacyFile().writeAsString(
      jsonEncode(legacyJson(enabled: false, apiKeyRef: 'file0600')),
    );
    final store = AsrProfileStore();
    final loaded = await store.load();
    expect(loaded.profiles, hasLength(1));
    expect(loaded.profiles.single.secretRef, AsrSecretRefs.legacyFile);
    expect(loaded.activeProfileId, 'p_legacy001');
    expect(loaded.autoTranscribe, isFalse);

    // Persisted schema-2 document keeps both activeProfileId and autoTranscribe=false.
    final second = await store.load();
    expect(second.migratedLegacy, isFalse);
    expect(second.activeProfileId, 'p_legacy001');
    expect(second.autoTranscribe, isFalse);
  });

  test('maps disabled flag without baseUrl to activeProfileId null', () async {
    await legacyFile().writeAsString(
      jsonEncode(
        legacyJson(enabled: false, baseUrl: '', apiKeyRef: 'file0600'),
      ),
    );
    final loaded = await AsrProfileStore().load();
    expect(loaded.profiles, hasLength(1));
    expect(loaded.activeProfileId, isNull);
    expect(loaded.autoTranscribe, isFalse);
  });

  test('maps inference protocol and memory ref', () async {
    await legacyFile().writeAsString(
      jsonEncode(
        legacyJson(
          protocol: 'inference',
          mode: 'batch',
          apiKeyRef: 'memory',
        ),
      ),
    );
    final loaded = await AsrProfileStore().load();
    final profile = loaded.profiles.single;
    expect(profile.provider, AsrProviderIds.inference);
    expect(profile.mode, AsrMode.batch);
    expect(profile.secretRef, isNull);
  });

  test('migration does not touch legacy api-key file backend', () async {
    final oldSecret = File(pathOf('asr_api_key'));
    await oldSecret.writeAsString('sk-legacy');
    await legacyFile().writeAsString(jsonEncode(legacyJson(apiKeyRef: 'file0600')));

    final loaded = await AsrProfileStore().load();
    expect(loaded.profiles.single.secretRef, AsrSecretRefs.legacyFile);
    expect(await oldSecret.readAsString(), 'sk-legacy');
    expect(await legacyFile().exists(), isTrue);
  });

  test('pending legacy journal blocks migration until cleared', () async {
    await legacyFile().writeAsString(jsonEncode(legacyJson()));
    final journal = AsrSecretSaveJournal();
    expect(
      await journal.mark(op: AsrSecretSaveRecord.opWrite, targetRef: 'keychain'),
      isTrue,
    );

    final blocked = await AsrProfileStore().load();
    expect(blocked.profiles, isEmpty);
    expect(blocked.migratedLegacy, isFalse);
    expect(await profilesFile().exists(), isFalse);
    expect(await journalFile().exists(), isTrue);

    expect(await journal.clear(), isTrue);
    final migrated = await AsrProfileStore().load();
    expect(migrated.migratedLegacy, isTrue);
    expect(migrated.profiles.single.id, 'p_legacy001');
  });

  test('legacy file missing leaves profiles empty and creates no file', () async {
    final loaded = await AsrProfileStore().load();
    expect(loaded.profiles, isEmpty);
    expect(loaded.migratedLegacy, isFalse);
    expect(loaded.corrupt, isFalse);
    expect(await profilesFile().exists(), isFalse);
  });

  test('legacy JSON without recognizable fields does not migrate', () async {
    await legacyFile().writeAsString('{"unrelated":true,"version":1}');
    final loaded = await AsrProfileStore().load();
    expect(loaded.migratedLegacy, isFalse);
    expect(loaded.corrupt, isFalse);
    expect(loaded.profiles, isEmpty);
    expect(loaded.activeProfileId, isNull);
    expect(await profilesFile().exists(), isFalse);
  });

  test('legacy file corrupt fails closed without creating an empty profile', () async {
    const corrupt = '{broken';
    await legacyFile().writeAsString(corrupt);
    final loaded = await AsrProfileStore().load();
    expect(loaded.migratedLegacy, isFalse);
    expect(loaded.profiles, isEmpty);
    expect(loaded.activeProfileId, isNull);
    expect(await profilesFile().exists(), isFalse);
    expect(await legacyFile().readAsString(), corrupt);
  });
}
