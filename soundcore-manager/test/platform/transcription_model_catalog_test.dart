import 'dart:io';

import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _ExpectedModel = ({
  String repo,
  String revision,
  String family,
  String quant,
  String license,
  bool supportsContext,
  bool isoLanguageCodes,
  bool needsPunctuationFix,
  int minRamMb,
  String tier,
  bool recommended,
  List<String> languages,
  int totalBytes,
  List<(String, int, String)> files,
});

const Map<String, _ExpectedModel> _expectedModels = <String, _ExpectedModel>{
  'cohere-transcribe-2.0-nano-8bit': (
    repo: 'mlx-community/cohere-transcribe-2.0-nano-8bit',
    revision: 'a672c2ff33b580749bd81473b4526a1a0b021e9f',
    family: 'cohere_asr_v2',
    quant: '8bit',
    license: 'Apache-2.0',
    supportsContext: false,
    isoLanguageCodes: true,
    needsPunctuationFix: true,
    minRamMb: 1024,
    tier: 'lightweight',
    recommended: false,
    languages: <String>[
      'ar',
      'de',
      'el',
      'en',
      'es',
      'fr',
      'it',
      'ja',
      'ko',
      'nl',
      'pl',
      'pt',
      'vi',
      'zh',
    ],
    totalBytes: 568348043,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        564756357,
        'f2f6c7d47702ff49b4b17d94f1876d92e136d6abfd74cc2364ddf0769764790f',
      ),
      (
        'model.safetensors.index.json',
        121012,
        'dec1badb7abe7cf7402daba85a426daafcfda7ca8c437b697013c9235f35dc74',
      ),
      (
        'config.json',
        2422,
        '1d19bb6e8606415cc7471971fc8dd9fb06793167c2205a926584f1e98a73bc59',
      ),
      (
        'processor_config.json',
        1187,
        'c6b8badb39b4621af0348edf9c2fca088ff178d8b6e664933c5023ced493b773',
      ),
      (
        'tokenizer.json',
        1816684,
        'e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5',
      ),
      (
        'tokenizer_config.json',
        4238,
        '9acb489676f6933e83f121cb0974d1f055b283dca5b7bf7c99cc647c7942abc3',
      ),
      (
        'special_tokens_map.json',
        4086,
        'd385b32b139031cd70ae6d5010b6ad47803e4e5e672418a8e2a10353eddb09bf',
      ),
      (
        'alignment_tokenizer/tokenizer.json',
        1639617,
        'f8cc0473d6eddf38289a2084c3a12bbf211911ff95819fe5f3ee43c113bb1587',
      ),
      (
        'alignment_tokenizer/tokenizer_config.json',
        269,
        '0c661b8af99274bf302673793b8e85ae90050d330a8be42cf121f61c64c75f68',
      ),
      (
        'generation_config.json',
        250,
        '66f1c7bee7c16a0ec29b660a9c178693aa3aebc527b5b49491eae5485f947bf4',
      ),
      (
        'chat_template.jinja',
        1921,
        '54a355aeca36937a3152140f93316847497717c68bdcbd534ec0db154812746c',
      ),
    ],
  ),
  'qwen3-asr-0.6b-8bit': (
    repo: 'mlx-community/Qwen3-ASR-0.6B-8bit',
    revision: '89e96d92ba34aca20b3e29fb10cc284097d1219f',
    family: 'qwen3_asr',
    quant: '8bit',
    license: 'Apache-2.0',
    supportsContext: true,
    isoLanguageCodes: false,
    needsPunctuationFix: false,
    minRamMb: 2048,
    tier: 'default',
    recommended: true,
    languages: <String>['30 languages', '22 Chinese dialects'],
    totalBytes: 1010771234,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        1006229426,
        'b5bfe4abc1b4c6e58b633096682ec2b6297298add1527119936107d211adf0e8',
      ),
      (
        'model.safetensors.index.json',
        71815,
        'caa32ece76c395ba241533eb4aceb0efbc72488ef3d8d2fd3c677ce068dad57d',
      ),
      (
        'config.json',
        7187,
        '5d104a945fed08728ab010f12bf3ce5ab4d0794bba276d81bff5bd83ae9d2be0',
      ),
      (
        'tokenizer_config.json',
        12487,
        '4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c',
      ),
      (
        'vocab.json',
        2776833,
        'ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910',
      ),
      (
        'merges.txt',
        1671853,
        '8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5',
      ),
      (
        'preprocessor_config.json',
        330,
        '45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d',
      ),
      (
        'generation_config.json',
        142,
        '1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c',
      ),
      (
        'chat_template.json',
        1161,
        '75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff',
      ),
    ],
  ),
  'qwen3-asr-1.7b-8bit': (
    repo: 'mlx-community/Qwen3-ASR-1.7B-8bit',
    revision: 'a8379a2e2f9e313c9292cdf1af4055ab56d50d55',
    family: 'qwen3_asr',
    quant: '8bit',
    license: 'Apache-2.0',
    supportsContext: true,
    isoLanguageCodes: false,
    needsPunctuationFix: false,
    minRamMb: 4096,
    tier: 'flagship',
    recommended: false,
    languages: <String>['30 languages', '22 Chinese dialects'],
    totalBytes: 2467856503,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        2463307541,
        'bf304b009cc7eca79283056f787b44c952d24ac22cec787b39732bba3c23c13c',
      ),
      (
        'model.safetensors.index.json',
        78968,
        '0a5d0ec11188602242ff81a9969883d0fdeb98cd5d85cd1413089d897c201af5',
      ),
      (
        'config.json',
        7188,
        '1b76b3b6c655fc54595da025f7a96474ad9fa86363303fbdd61a7d8483ccfaf7',
      ),
      (
        'tokenizer_config.json',
        12487,
        '4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c',
      ),
      (
        'vocab.json',
        2776833,
        'ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910',
      ),
      (
        'merges.txt',
        1671853,
        '8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5',
      ),
      (
        'preprocessor_config.json',
        330,
        '45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d',
      ),
      (
        'generation_config.json',
        142,
        '1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c',
      ),
      (
        'chat_template.json',
        1161,
        '75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff',
      ),
    ],
  ),
  'glm-asr-nano-2512-4bit': (
    repo: 'mlx-community/GLM-ASR-Nano-2512-4bit',
    revision: '35553fa5bebfcc3ece3ce7d47b98827cb0ac9eef',
    family: 'glmasr',
    quant: '4bit',
    license: 'MIT',
    supportsContext: false,
    isoLanguageCodes: false,
    needsPunctuationFix: false,
    minRamMb: 2048,
    tier: 'dialect',
    recommended: false,
    languages: <String>['zh', 'en', 'yue'],
    totalBytes: 1288403898,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        1281444421,
        '88f3f3e72a7e8c486d599bf5c4a5c9ce9410739cfb55e45780e466bbd2a22c57',
      ),
      (
        'model.safetensors.index.json',
        119993,
        '952c4a7ef1a29be8d1bc4298672f27a8c93f8c5d564885858be8cc4d4cfd37db',
      ),
      (
        'config.json',
        710,
        '0e12b620f5be25e577cf6f073fcfb43f7e1c528aea94fd267058f0029708b5af',
      ),
      (
        'tokenizer.json',
        6834995,
        '6a3ea16b7964ccb586b8ef90b3044470c79a4a7b41968546347de3c04ed3b6eb',
      ),
      (
        'tokenizer_config.json',
        3779,
        'e7c52c3d75bddeffa45e54e7f3d44dba89e9eab36ffdef47ad448ae9284c81d3',
      ),
    ],
  ),
  'whisper-large-v3-turbo-asr-8bit': (
    repo: 'mlx-community/whisper-large-v3-turbo-asr-8bit',
    revision: 'f0fca477e0a885ef4a61088d6cbbc8fc25e53268',
    family: 'whisper',
    quant: '8bit',
    license: 'MIT',
    supportsContext: false,
    isoLanguageCodes: false,
    needsPunctuationFix: true,
    minRamMb: 2048,
    tier: 'multilingual',
    recommended: false,
    languages: <String>['99 languages'],
    totalBytes: 868345830,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        863658987,
        '9564a6a5d66637e9207234f6c17ea583162c4edc35fd44a087e37768bf5ffc5b',
      ),
      (
        'model.safetensors.index.json',
        68118,
        'e7e2059e00a17e2964de92c47aaf1475bdc9edab8937a578bc21cb6a6f01d37a',
      ),
      (
        'tokenizer.json',
        2710337,
        '297b13372ac43916285644fb9687add3cc62ee2a1adb60da3dc25cc94c1871fd',
      ),
      (
        'vocab.json',
        1036558,
        'e2aa043ef015641d363d8288e7c241c85e36a5c761fb303598e0710233344387',
      ),
      (
        'merges.txt',
        493869,
        '2df2990a395e35e8dfbc7511e08c12d56018d8d04691e0133e5d63b21e154dc6',
      ),
      (
        'normalizer.json',
        52666,
        'bf1c507dc8724ca9cf9903640dacfb69dae2f00edee4f21ceba106a7392f26dd',
      ),
      (
        'added_tokens.json',
        34648,
        '3c51f66c4c21f9e126970078f11ae77a78c74aee8df606ee9daba86e467108e0',
      ),
      (
        'config.json',
        1506,
        '9a0fa244c2ddc59048da5da250655c20cdc5c161204feaae7298d98e9ed838bb',
      ),
      (
        'generation_config.json',
        3772,
        'cce11bfe3aaa6ae9e072ea2637caaec8795e68d9b67e655a5af16ee509681a4c',
      ),
      (
        'special_tokens_map.json',
        2186,
        'baea4ea09372eb4fca86b4e4346139fd73cb807d5087e9de0948e971739c3e74',
      ),
      (
        'tokenizer_config.json',
        282843,
        '844b642c73a91359722f47b35705f7174686df33d252695d8572cf9ac03a6389',
      ),
      (
        'preprocessor_config.json',
        340,
        '7ccc62c6f2765af1f3b46c00c9b5894426835a05021c8b9c01eecb6dfb542711',
      ),
    ],
  ),
};

const List<String> _expectedOrder = <String>[
  'cohere-transcribe-2.0-nano-8bit',
  'qwen3-asr-0.6b-8bit',
  'qwen3-asr-1.7b-8bit',
  'glm-asr-nano-2512-4bit',
  'whisper-large-v3-turbo-asr-8bit',
];

void main() {
  group('catalog data', () {
    test('lists exactly the five curated OSI models in order', () {
      expect(
        TranscriptionModelCatalog.models.map((model) => model.id).toList(),
        _expectedOrder,
      );
      expect(TranscriptionModelCatalog.catalogVersion, '2');
      expect(TranscriptionModelCatalog.defaultModelId, 'qwen3-asr-0.6b-8bit');
      expect(
        TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        ),
        isNotNull,
      );
      expect(
        TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!.recommended,
        isTrue,
      );
      expect(
        TranscriptionModelCatalog.models
            .where((model) => model.recommended)
            .map((model) => model.id)
            .toList(),
        <String>['qwen3-asr-0.6b-8bit'],
      );
      expect(
        TranscriptionModelCatalog.models.map((model) => model.id).toSet(),
        hasLength(TranscriptionModelCatalog.models.length),
      );
      expect(TranscriptionModelCatalog.byId('missing'), isNull);
      expect(TranscriptionModelCatalog.byId(''), isNull);
      expect(TranscriptionModelCatalog.byId('qwen3-asr-0.6b-q4km'), isNull);
      for (final model in TranscriptionModelCatalog.models) {
        expect(TranscriptionModelCatalog.byId(model.id), same(model));
      }
    });

    test(
      'pins exact catalog metadata and per-file path/bytes/sha256/revision',
      () {
        expect(
          TranscriptionModelCatalog.models.map((model) => model.id).toSet(),
          _expectedModels.keys.toSet(),
        );
        final shaPattern = RegExp(r'^[0-9a-f]{64}$');
        final revisionPattern = RegExp(r'^[0-9a-f]{40}$');
        final pathSegmentPattern = RegExp(
          r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$',
        );

        for (final model in TranscriptionModelCatalog.models) {
          final entry = _expectedModels[model.id];
          expect(entry, isNotNull, reason: 'unexpected id ${model.id}');
          expect(model.repo, entry!.repo);
          expect(model.revision, entry.revision);
          expect(revisionPattern.hasMatch(model.revision), isTrue);
          expect(model.family, entry.family);
          expect(model.quant, entry.quant);
          expect(model.license, entry.license);
          expect(model.supportsContext, entry.supportsContext);
          expect(model.isoLanguageCodes, entry.isoLanguageCodes);
          expect(model.needsPunctuationFix, entry.needsPunctuationFix);
          expect(model.minRamMb, entry.minRamMb);
          expect(model.tier, entry.tier);
          expect(model.recommended, entry.recommended);
          expect(model.languages, entry.languages);
          expect(model.displayName.trim(), isNotEmpty);
          expect(model.minRamMb, greaterThan(0));
          expect(model.tier.trim(), isNotEmpty);

          expect(model.fileCount, entry.files.length);
          expect(model.bytes, entry.totalBytes);
          expect(
            model.files
                .map((file) => (file.path, file.bytes, file.sha256))
                .toList(),
            entry.files,
          );
          expect(
            model.files.map((file) => file.path).toSet(),
            hasLength(model.files.length),
          );
          for (final file in model.files) {
            expect(file.required, isTrue, reason: file.path);
            expect(file.bytes, greaterThan(0), reason: file.path);
            expect(shaPattern.hasMatch(file.sha256), isTrue, reason: file.path);
            expect(file.path.startsWith('/'), isFalse);
            expect(file.path.endsWith('/'), isFalse);
            expect(file.path.contains(r'\'), isFalse);
            for (final segment in file.path.split('/')) {
              expect(segment.isEmpty, isFalse, reason: file.path);
              expect(segment, isNot('.'), reason: file.path);
              expect(segment, isNot('..'), reason: file.path);
              expect(
                pathSegmentPattern.hasMatch(segment),
                isTrue,
                reason: file.path,
              );
            }
          }
          int sum = 0;
          for (final file in model.files) {
            sum += file.bytes;
          }
          expect(model.bytes, sum);
        }
      },
    );

    test('locks the Cohere ISO language list for strict helper validation', () {
      final cohere = TranscriptionModelCatalog.byId(
        'cohere-transcribe-2.0-nano-8bit',
      )!;
      expect(cohere.family, 'cohere_asr_v2');
      expect(cohere.isoLanguageCodes, isTrue);
      expect(cohere.supportsContext, isFalse);
      expect(cohere.needsPunctuationFix, isTrue);
      expect(cohere.languages, <String>[
        'ar',
        'de',
        'el',
        'en',
        'es',
        'fr',
        'it',
        'ja',
        'ko',
        'nl',
        'pl',
        'pt',
        'vi',
        'zh',
      ]);
      for (final id in _expectedOrder.where(
        (id) => id != 'cohere-transcribe-2.0-nano-8bit',
      )) {
        expect(
          TranscriptionModelCatalog.byId(id)!.isoLanguageCodes,
          isFalse,
          reason: id,
        );
      }
    });

    test('every model pins its URLs to the exact commit revision', () {
      for (final model in TranscriptionModelCatalog.models) {
        expect(model.sources, hasLength(1));
        final source = model.sources.single;
        expect(source.kind, TranscriptionModelSourceKind.huggingFace);
        expect(source.repo, model.repo);
        expect(source.revision, model.revision);
        expect(source.path, isEmpty);
        expect(source.baseUrl, 'https://huggingface.co');
        expect(
          source.url,
          'https://huggingface.co/${model.repo}/resolve/${model.revision}/',
        );
        expect(model.sourceUrls, hasLength(model.files.length));
        for (var i = 0; i < model.files.length; i++) {
          final file = model.files[i];
          final expectedUrl =
              'https://huggingface.co/${model.repo}/resolve/'
              '${model.revision}/${file.path}';
          expect(source.urlFor(file.path), expectedUrl);
          expect(model.sourceUrls[i], expectedUrl);
          expect(model.sourceUrls[i], isNot(contains('/resolve/main/')));
          expect(model.sourceUrls[i], isNot(contains('/resolve/master/')));
          expect(Uri.parse(model.sourceUrls[i]).isAbsolute, isTrue);
          expect(
            Uri.parse(model.sourceUrls[i]).path,
            '/${model.repo}/resolve/${model.revision}/${file.path}',
          );
        }
      }
    });

    test('contains no non-OSI model or unofficial mirror in the data', () {
      final source = File('lib/platform/transcription_model_catalog.dart')
          .readAsStringSync();
      final lower = source.toLowerCase();
      final bannedModelNames = <String>[
        'sense'
            'voice',
        'para'
            'former',
        'fun'
            'asr',
        'fun'
            'asr-nano',
        'nemotron',
      ];
      final bannedHosts = <String>[
        'hf-'
            'mirror.com',
        'handy-'
            'computer/',
      ];
      final catalogText = <String>[
        for (final model in TranscriptionModelCatalog.models) ...<String>[
          model.id,
          model.displayName,
          model.family,
          model.license,
          for (final file in model.files) file.path,
          for (final source in model.sources) ...<String>[
            source.repo,
            source.revision,
            source.url,
            for (final file in model.files) source.urlFor(file.path),
          ],
        ],
        TranscriptionModelCatalog.catalogVersion,
      ].join('\n').toLowerCase();
      for (final needle in bannedModelNames) {
        expect(lower, isNot(contains(needle)));
        expect(catalogText, isNot(contains(needle)));
      }
      for (final needle in bannedHosts) {
        expect(lower, isNot(contains(needle)));
        expect(catalogText, isNot(contains(needle)));
      }
      expect(lower, isNot(contains('gguf')));
      expect(catalogText, isNot(contains('gguf')));
      for (final model in TranscriptionModelCatalog.models) {
        expect(
          <String>{'Apache-2.0', 'MIT'},
          contains(model.license),
          reason: model.id,
        );
      }
    });

    test('catalog stays pure data without file, process or network APIs', () {
      final source = File('lib/platform/transcription_model_catalog.dart')
          .readAsStringSync();
      for (final needle in const <String>[
        'dart:io',
        'Process.',
        'HttpClient',
        'Socket',
        'path_provider',
        'Directory.systemTemp',
      ]) {
        expect(source, isNot(contains(needle)), reason: 'catalog has $needle');
      }
      expect(
        RegExp(r'(?<![A-Za-z0-9_])File\s*\(').hasMatch(source),
        isFalse,
        reason: 'catalog must not construct files',
      );
      expect(
        RegExp(r'(?<![A-Za-z0-9_])Directory\s*\(').hasMatch(source),
        isFalse,
        reason: 'catalog must not construct directories',
      );
    });
  });

  group('source URL construction', () {
    test('huggingFace source builds the pinned revision URL', () {
      const revision = '89e96d92ba34aca20b3e29fb10cc284097d1219f';
      const source = TranscriptionModelSource.huggingFace(
        repo: 'org/repo',
        revision: revision,
      );
      expect(source.url, 'https://huggingface.co/org/repo/resolve/$revision/');
      expect(
        source.urlFor('nested/model.safetensors'),
        'https://huggingface.co/org/repo/resolve/$revision/'
        'nested/model.safetensors',
      );
      expect(
        source.uri,
        Uri.parse('https://huggingface.co/org/repo/resolve/$revision/'),
      );
      expect(source.kind, TranscriptionModelSourceKind.huggingFace);
      expect(source.revision, revision);

      const singleFile = TranscriptionModelSource.huggingFace(
        repo: 'org/repo',
        revision: revision,
        path: 'config.json',
      );
      expect(
        singleFile.url,
        'https://huggingface.co/org/repo/resolve/$revision/config.json',
      );
    });

    test('modelScope source builds the documented pinned resolve URL', () {
      const revision = '35553fa5bebfcc3ece3ce7d47b98827cb0ac9eef';
      const source = TranscriptionModelSource.modelScope(
        repo: 'org/repo',
        revision: revision,
        path: 'nested/config.json',
      );
      expect(
        source.url,
        'https://modelscope.cn/models/org/repo/resolve/$revision/'
        'nested/config.json',
      );
      expect(source.kind, TranscriptionModelSourceKind.modelScope);
      expect(source.revision, revision);
      expect(
        source.urlFor('alignment_tokenizer/tokenizer.json'),
        'https://modelscope.cn/models/org/repo/resolve/$revision/'
        'alignment_tokenizer/tokenizer.json',
      );
    });

    test('custom mirror joins the root URL with each relative path', () {
      const root = TranscriptionModelSource.custom(
        url: 'https://mirror.example/models',
      );
      expect(root.kind, TranscriptionModelSourceKind.customMirror);
      expect(root.repo, isEmpty);
      expect(root.revision, isEmpty);
      expect(root.path, isEmpty);
      expect(root.url, 'https://mirror.example/models');
      expect(
        root.urlFor('config.json'),
        'https://mirror.example/models/config.json',
      );
      expect(
        root.urlFor('alignment_tokenizer/tokenizer.json'),
        'https://mirror.example/models/alignment_tokenizer/tokenizer.json',
      );

      const trailingSlash = TranscriptionModelSource.custom(
        url: 'https://mirror.example/models/',
      );
      expect(
        trailingSlash.urlFor('config.json'),
        'https://mirror.example/models/config.json',
      );

      const withQuery = TranscriptionModelSource.custom(
        url: 'https://mirror.example/base?token=abc',
      );
      expect(
        withQuery.urlFor('config.json'),
        'https://mirror.example/base/config.json?token=abc',
      );

      const singleFile = TranscriptionModelSource.custom(
        url: 'https://mirror.example/models/file.safetensors?token=abc',
      );
      expect(
        singleFile.url,
        'https://mirror.example/models/file.safetensors?token=abc',
      );

      const rootedPath = TranscriptionModelSource.custom(
        url: 'https://mirror.example/base',
        path: 'nested/config.json',
      );
      expect(rootedPath.url, 'https://mirror.example/base/nested/config.json');
    });

    test('trailing slashes in a base URL are normalized', () {
      const source = TranscriptionModelSource.huggingFace(
        repo: 'org/repo',
        revision: '0123456789abcdef0123456789abcdef01234567',
        path: 'config.json',
        baseUrl: 'http://127.0.0.1:8080///',
      );
      expect(
        source.url,
        'http://127.0.0.1:8080/org/repo/resolve/'
        '0123456789abcdef0123456789abcdef01234567/config.json',
      );
    });
  });
}
