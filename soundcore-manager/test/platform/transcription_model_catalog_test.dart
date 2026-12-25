import 'dart:io';

import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _ExpectedModel = ({
  String repo,
  String revision,
  String modelScopeRevision,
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
  'qwen3-asr-0.6b-8bit': (
    repo: 'mlx-community/Qwen3-ASR-0.6B-8bit',
    revision: '89e96d92ba34aca20b3e29fb10cc284097d1219f',
    modelScopeRevision: '54e4c7130621e78fd227cf3a49893c670d9057f1',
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
    modelScopeRevision: '579e237ce6ec925252973afe835d2f98a138602f',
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
  'whisper-large-v3-asr-8bit': (
    repo: 'mlx-community/whisper-large-v3-asr-8bit',
    revision: '312652b62e45bb72b92e30270e9593f681a3b774',
    modelScopeRevision: '0072babc968b6ee0a4b35387f2ae7ded55a41285',
    family: 'whisper',
    quant: '6bit',
    license: 'MIT',
    supportsContext: false,
    isoLanguageCodes: false,
    needsPunctuationFix: true,
    minRamMb: 3072,
    tier: 'multilingual',
    recommended: false,
    languages: <String>['99 languages'],
    totalBytes: 1265830720,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        1261290490,
        'd58c595290b277bd7e5f3ac8922aa9275cd8bdf1de903e8448daab5a93dbdefd',
      ),
      (
        'model.safetensors.index.json',
        151184,
        'b77404376b7106f830263e1ffb3b700e2151c52afcc886d5f994149bb017b028',
      ),
      (
        'tokenizer.json',
        2480617,
        '6d8cbd7cd0d8d5815e478dac67b85a26bbe77c1f5e0c6d76d1ce2abc0e5f21ca',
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
        1530,
        '945e2a85d9e387480ff2fc80101d08d3eecbfc5aa2a2162568f1318c14b201cc',
      ),
      (
        'generation_config.json',
        3903,
        'fbdfa70135de9b1d31553393f14e80aaeb1936ea36576b2ba864055943c09d23',
      ),
      (
        'special_tokens_map.json',
        2072,
        '1c70773c078cb2ca96e0fcff113102f1d3e2b1504272c3bb63b035d4a6700d87',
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
  'qwen3-asr-0.6b-8bit',
  'qwen3-asr-1.7b-8bit',
  'whisper-large-v3-asr-8bit',
];

void main() {
  group('catalog data', () {
    test('lists exactly the three curated OSI models in order', () {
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
      expect(
        TranscriptionModelCatalog.byId('whisper-large-v3-turbo-asr-8bit'),
        isNull,
      );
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

    test(
      'every model pins both Hugging Face and ModelScope URLs to exact revisions',
      () {
        final revisionPattern = RegExp(r'^[0-9a-f]{40}$');
        for (final model in TranscriptionModelCatalog.models) {
          final expected = _expectedModels[model.id]!;
          expect(model.sources, hasLength(2));
          final hf = model.sources[0];
          final ms = model.sources[1];

          expect(hf.kind, TranscriptionModelSourceKind.huggingFace);
          expect(hf.repo, model.repo);
          expect(hf.revision, model.revision);
          expect(hf.path, isEmpty);
          expect(hf.baseUrl, 'https://huggingface.co');
          expect(
            hf.url,
            'https://huggingface.co/${model.repo}/resolve/${model.revision}/',
          );

          expect(ms.kind, TranscriptionModelSourceKind.modelScope);
          expect(ms.repo, model.repo);
          expect(ms.revision, expected.modelScopeRevision);
          expect(revisionPattern.hasMatch(ms.revision), isTrue);
          expect(ms.path, isEmpty);
          expect(ms.baseUrl, 'https://modelscope.cn');
          expect(
            ms.url,
            'https://modelscope.cn/models/${model.repo}/resolve/'
            '${expected.modelScopeRevision}/',
          );

          expect(model.sourceUrls, hasLength(model.files.length * 2));
          for (var i = 0; i < model.files.length; i++) {
            final file = model.files[i];
            final expectedHfUrl =
                'https://huggingface.co/${model.repo}/resolve/'
                '${model.revision}/${file.path}';
            final expectedMsUrl =
                'https://modelscope.cn/models/${model.repo}/resolve/'
                '${expected.modelScopeRevision}/${file.path}';
            expect(hf.urlFor(file.path), expectedHfUrl);
            expect(ms.urlFor(file.path), expectedMsUrl);
            expect(model.sourceUrls[i], expectedHfUrl);
            expect(model.sourceUrls[model.files.length + i], expectedMsUrl);
            for (final url in <String>[expectedHfUrl, expectedMsUrl]) {
              expect(url, isNot(contains('/resolve/main/')));
              expect(url, isNot(contains('/resolve/master/')));
              expect(Uri.parse(url).isAbsolute, isTrue);
            }
          }
        }
      },
    );

    test('sourcesFor orders and filters candidates by download source preference', () {
      expect(
        TranscriptionModelDownloadSource.parse('auto'),
        TranscriptionModelDownloadSource.auto,
      );
      expect(
        TranscriptionModelDownloadSource.parse('modelscope'),
        TranscriptionModelDownloadSource.modelScope,
      );
      expect(
        TranscriptionModelDownloadSource.parse('huggingface'),
        TranscriptionModelDownloadSource.huggingFace,
      );
      expect(
        TranscriptionModelDownloadSource.parse('mirror'),
        TranscriptionModelDownloadSource.customMirror,
      );
      expect(
        TranscriptionModelDownloadSource.parse('unknown'),
        TranscriptionModelDownloadSource.auto,
      );
      expect(
        TranscriptionModelDownloadSource.parse(null),
        TranscriptionModelDownloadSource.auto,
      );

      for (final model in TranscriptionModelCatalog.models) {
        final zhAuto = model.sourcesFor(
          preference: TranscriptionModelDownloadSource.auto,
          preferModelScope: true,
        );
        expect(
          zhAuto.map((s) => s.kind).toList(),
          <TranscriptionModelSourceKind>[
            TranscriptionModelSourceKind.modelScope,
            TranscriptionModelSourceKind.huggingFace,
          ],
        );

        final enAuto = model.sourcesFor(
          preference: TranscriptionModelDownloadSource.auto,
          preferModelScope: false,
        );
        expect(
          enAuto.map((s) => s.kind).toList(),
          <TranscriptionModelSourceKind>[
            TranscriptionModelSourceKind.huggingFace,
            TranscriptionModelSourceKind.modelScope,
          ],
        );

        final onlyMs = model.sourcesFor(
          preference: TranscriptionModelDownloadSource.modelScope,
        );
        expect(
          onlyMs.map((s) => s.kind).toList(),
          <TranscriptionModelSourceKind>[
            TranscriptionModelSourceKind.modelScope,
          ],
        );

        final onlyHf = model.sourcesFor(
          preference: TranscriptionModelDownloadSource.huggingFace,
        );
        expect(
          onlyHf.map((s) => s.kind).toList(),
          <TranscriptionModelSourceKind>[
            TranscriptionModelSourceKind.huggingFace,
          ],
        );

        final onlyCustom = model.sourcesFor(
          preference: TranscriptionModelDownloadSource.customMirror,
        );
        expect(onlyCustom, isEmpty);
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
