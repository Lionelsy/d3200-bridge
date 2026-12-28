// Saved-configuration identity and credential fingerprint for the ASR profile
// verification gate. These are pure functions over AsrProfile and
// AsrSecretBundle: no I/O, no network, no runtime state.
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_profile_match.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:flutter_test/flutter_test.dart';

AsrProfile _profile({
  String id = 'p_match001',
  String provider = AsrProviderIds.openAi,
  String label = 'OpenAI',
  String baseUrl = 'https://api.example.com/v1',
  String model = 'gpt-transcribe',
  String language = 'zh',
  AsrMode mode = AsrMode.auto,
  int chunkSeconds = 6,
  int timeoutMs = 15000,
  Map<String, Object?> options = const <String, Object?>{
    'fieldProfile': 'openai',
    'authMode': 'apiKey',
  },
  String? secretRef = 'memory:p_match001',
  String? verifiedAt,
}) => AsrProfile(
  id: id,
  label: label,
  provider: provider,
  baseUrl: baseUrl,
  model: model,
  language: language,
  mode: mode,
  chunkSeconds: chunkSeconds,
  timeoutMs: timeoutMs,
  options: options,
  secretRef: secretRef,
  verifiedAt: verifiedAt,
);

AsrProfile _localEngineProfile() => AsrProfile(
  id: AsrLocalEngineOptions.profileId,
  label: 'Local engine',
  provider: AsrProviderIds.inference,
  mode: AsrMode.batch,
  options: const <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
    AsrLocalEngineOptions.optionIdleTimeoutSeconds: 120,
  },
);

void main() {
  test('identical profiles match and ignore verifiedAt/secretRef', () {
    final saved = _profile(
      secretRef: 'memory:p_match001',
      verifiedAt: '2026-12-29T00:00:00.000Z',
    );
    final draftWithoutMarkers = _profile(secretRef: null, verifiedAt: null);
    expect(asrProfileMatchesSaved(draftWithoutMarkers, saved), isTrue);
    expect(asrProfileMatchesSaved(saved, draftWithoutMarkers), isTrue);

    final otherMarkers = _profile(
      secretRef: 'keychain:p_match001',
      verifiedAt: '2026-01-01T00:00:00.000Z',
    );
    expect(asrProfileMatchesSaved(otherMarkers, saved), isTrue);
    expect(asrProfileMatchesSaved(saved, otherMarkers), isTrue);

    // Distinct instances carrying the same configuration match.
    expect(asrProfileMatchesSaved(_profile(), _profile()), isTrue);
    expect(asrProfileMatchesSaved(saved.copyWith(), saved), isTrue);
  });

  test('every configuration field difference breaks the match', () {
    final saved = _profile();
    final differing = <String, AsrProfile>{
      'id': _profile(id: 'p_match002'),
      'provider': _profile(provider: AsrProviderIds.inference),
      'label': _profile(label: 'Renamed'),
      'baseUrl': _profile(baseUrl: 'https://api.example.com/v2'),
      'model': _profile(model: 'gpt-other'),
      'language': _profile(language: 'en'),
      'mode': _profile(mode: AsrMode.batch),
      'chunkSeconds': _profile(chunkSeconds: 7),
      'timeoutMs': _profile(timeoutMs: 16000),
      'option key added': _profile(
        options: const <String, Object?>{
          'fieldProfile': 'openai',
          'authMode': 'apiKey',
          'extra': 'value',
        },
      ),
      'option key removed': _profile(
        options: const <String, Object?>{'fieldProfile': 'openai'},
      ),
      'option fieldProfile value': _profile(
        options: const <String, Object?>{
          'fieldProfile': 'minimal',
          'authMode': 'apiKey',
        },
      ),
      'option authMode value': _profile(
        options: const <String, Object?>{
          'fieldProfile': 'openai',
          'authMode': 'none',
        },
      ),
    };
    for (final entry in differing.entries) {
      expect(
        asrProfileMatchesSaved(entry.value, saved),
        isFalse,
        reason: 'a draft that differs on ${entry.key} must not match',
      );
      expect(
        asrProfileMatchesSaved(saved, entry.value),
        isFalse,
        reason: 'a saved profile that differs on ${entry.key} must not match',
      );
    }
    // Options are compared as a shallow map: key order does not matter.
    expect(
      asrProfileMatchesSaved(
        _profile(
          options: const <String, Object?>{
            'authMode': 'apiKey',
            'fieldProfile': 'openai',
          },
        ),
        saved,
      ),
      isTrue,
    );
  });

  test('the runtime local-engine token option is ignored on both sides', () {
    final plain = _profile();
    final withToken = _profile(
      options: const <String, Object?>{
        'fieldProfile': 'openai',
        'authMode': 'apiKey',
        AsrLocalEngineOptions.optionLocalEngineToken: 'runtime-token-abc',
      },
    );
    expect(asrProfileMatchesSaved(withToken, plain), isTrue);
    expect(asrProfileMatchesSaved(plain, withToken), isTrue);

    final otherToken = _profile(
      options: const <String, Object?>{
        'fieldProfile': 'openai',
        'authMode': 'apiKey',
        AsrLocalEngineOptions.optionLocalEngineToken: 'runtime-token-xyz',
      },
    );
    expect(asrProfileMatchesSaved(otherToken, withToken), isTrue);

    // The token is the only ignored option: any other difference still fails.
    final otherOptionDiffers = _profile(
      options: const <String, Object?>{
        'fieldProfile': 'minimal',
        'authMode': 'apiKey',
        AsrLocalEngineOptions.optionLocalEngineToken: 'runtime-token-abc',
      },
    );
    expect(asrProfileMatchesSaved(otherOptionDiffers, withToken), isFalse);
    expect(asrProfileMatchesSaved(otherOptionDiffers, plain), isFalse);
    expect(asrProfileMatchesSaved(withToken, otherOptionDiffers), isFalse);
    expect(
      asrProfileMatchesSaved(
        _profile(
          options: const <String, Object?>{
            AsrLocalEngineOptions.optionLocalEngineToken: 'only-token',
          },
        ),
        _profile(options: const <String, Object?>{}),
      ),
      isTrue,
    );

    final localSaved = _localEngineProfile();
    final localDraft = localSaved.copyWith(
      options: <String, Object?>{
        ...localSaved.options,
        AsrLocalEngineOptions.optionLocalEngineToken: 'runtime-token-abc',
      },
    );
    expect(asrProfileMatchesSaved(localDraft, localSaved), isTrue);
    expect(asrProfileMatchesSaved(localSaved, localDraft), isTrue);
    final localChanged = localSaved.copyWith(
      options: <String, Object?>{
        ...localSaved.options,
        AsrLocalEngineOptions.optionModelId: 'another-model',
        AsrLocalEngineOptions.optionLocalEngineToken: 'runtime-token-abc',
      },
    );
    expect(asrProfileMatchesSaved(localChanged, localSaved), isFalse);
    expect(asrProfileMatchesSaved(localSaved, localChanged), isFalse);
  });

  test('null saved never matches', () {
    expect(asrProfileMatchesSaved(_profile(), null), isFalse);
    expect(asrProfileMatchesSaved(_localEngineProfile(), null), isFalse);
    expect(
      asrProfileMatchesSaved(_profile(secretRef: null, verifiedAt: null), null),
      isFalse,
    );
  });

  test('credential fingerprint is stable and changes with any field', () {
    const full = AsrSecretBundle(
      apiKey: 'sk-key-one',
      appId: 'app-id-one',
      apiSecret: 'api-secret-one',
      accessToken: 'access-token-one',
    );
    final hex = RegExp(r'^[0-9a-f]{64}$');
    final fp = asrCredentialFingerprint(full);
    expect(fp, matches(hex));

    // Deterministic across equal instances.
    expect(
      asrCredentialFingerprint(
        const AsrSecretBundle(
          apiKey: 'sk-key-one',
          appId: 'app-id-one',
          apiSecret: 'api-secret-one',
          accessToken: 'access-token-one',
        ),
      ),
      fp,
    );

    // Lowercase hex SHA-256 of the UTF-8 JSON encoding of toJson(); empty
    // fields are omitted and an empty bundle hashes "{}".
    expect(
      fp,
      'ed95236656f19ccb24e014f4434d893f3cf172e85fa9b4113dd7fca21cbc0b81',
    );
    expect(
      asrCredentialFingerprint(const AsrSecretBundle(apiKey: 'sk-key-one')),
      'f9f8768c722a6018d369b6cde72105a51b1c1bac7d017411d9bc566d98711f8b',
    );
    expect(
      asrCredentialFingerprint(AsrSecretBundle.empty),
      '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a',
    );

    final variants = <String, AsrSecretBundle>{
      'apiKey changed': full.withField(AsrSecretFields.apiKey, 'sk-key-two'),
      'appId changed': full.withField(AsrSecretFields.appId, 'app-id-two'),
      'apiSecret changed': full.withField(
        AsrSecretFields.apiSecret,
        'api-secret-two',
      ),
      'accessToken changed': full.withField(
        AsrSecretFields.accessToken,
        'access-token-two',
      ),
      'apiKey cleared': full.withField(AsrSecretFields.apiKey, ''),
      'appId cleared': full.withField(AsrSecretFields.appId, ''),
      'apiSecret cleared': full.withField(AsrSecretFields.apiSecret, ''),
      'accessToken cleared': full.withField(AsrSecretFields.accessToken, ''),
    };
    final distinctPrints = <String>{fp};
    for (final entry in variants.entries) {
      final variant = asrCredentialFingerprint(entry.value);
      expect(variant, matches(hex), reason: '${entry.key} hash format');
      expect(variant, isNot(fp), reason: '${entry.key} must change the hash');
      distinctPrints.add(variant);
      for (final secret in <String>[...full.values, ...entry.value.values]) {
        expect(
          variant.contains(secret),
          isFalse,
          reason: '${entry.key} must not embed secret text',
        );
      }
    }
    expect(distinctPrints, hasLength(9));
    for (final secret in full.values) {
      expect(fp.contains(secret), isFalse);
    }
  });
}
