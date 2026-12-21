import 'dart:io';

import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('catalog data', () {
    test('lists exactly the four curated OSI models in order', () {
      expect(
        TranscriptionModelCatalog.models.map((model) => model.id).toList(),
        const <String>[
          'whisper-base-q8_0',
          'qwen3-asr-0.6b-q4km',
          'qwen3-asr-1.7b-q4km',
          'whisper-large-v3-turbo-q5km',
        ],
      );
      expect(TranscriptionModelCatalog.defaultModelId, 'qwen3-asr-0.6b-q4km');
      expect(
        TranscriptionModelCatalog.byId('qwen3-asr-0.6b-q4km')?.recommended,
        isTrue,
      );
      expect(
        TranscriptionModelCatalog.models
            .where((model) => model.recommended)
            .map((model) => model.id)
            .toList(),
        <String>['qwen3-asr-0.6b-q4km'],
      );
      expect(TranscriptionModelCatalog.byId('missing'), isNull);
      expect(TranscriptionModelCatalog.byId(''), isNull);
    });

    test('pins exact bytes, sha256, file name, license and HF source', () {
      const expected =
          <
            String,
            ({
              String fileName,
              int bytes,
              String sha256,
              String repo,
              String license,
              String quant,
              String family,
            })
          >{
            'whisper-base-q8_0': (
              fileName: 'whisper-base-Q8_0.gguf',
              bytes: 84962880,
              sha256: '81c069428bc8a24551a8169cf31cf09bcfd9d4cf50389ae281323c9aa9648c81',
              repo: 'handy-computer/whisper-base-gguf',
              license: 'Apache-2.0',
              quant: 'Q8_0',
              family: 'whisper',
            ),
            'qwen3-asr-0.6b-q4km': (
              fileName: 'Qwen3-ASR-0.6B-Q4_K_M.gguf',
              bytes: 589560480,
              sha256: '5b58f32a58ffa2c8783e0b0963485623e286e6272d953dfc9e28bc3447dee0c0',
              repo: 'handy-computer/Qwen3-ASR-0.6B-gguf',
              license: 'Apache-2.0',
              quant: 'Q4_K_M',
              family: 'qwen3-asr',
            ),
            'qwen3-asr-1.7b-q4km': (
              fileName: 'Qwen3-ASR-1.7B-Q4_K_M.gguf',
              bytes: 1319830496,
              sha256: 'b7afe3674f653fa84f712ed2440353c6e7cf7f93697fef76b05a26538b24844e',
              repo: 'handy-computer/Qwen3-ASR-1.7B-gguf',
              license: 'Apache-2.0',
              quant: 'Q4_K_M',
              family: 'qwen3-asr',
            ),
            'whisper-large-v3-turbo-q5km': (
              fileName: 'whisper-large-v3-turbo-Q5_K_M.gguf',
              bytes: 619628096,
              sha256: '06fc9923c09fb3ae878ea12c34d1be3ed18fad039ab14b4b045c7b6c40af56b2',
              repo: 'handy-computer/whisper-large-v3-turbo-gguf',
              license: 'MIT',
              quant: 'Q5_K_M',
              family: 'whisper',
            ),
          };

      final shaPattern = RegExp(r'^[0-9a-f]{64}$');
      for (final model in TranscriptionModelCatalog.models) {
        final entry = expected[model.id];
        expect(entry, isNotNull, reason: 'unexpected id ${model.id}');
        expect(model.fileName, entry!.fileName);
        expect(model.bytes, entry.bytes);
        expect(model.sha256, entry.sha256);
        expect(model.license, entry.license);
        expect(model.quant, entry.quant);
        expect(model.family, entry.family);
        expect(shaPattern.hasMatch(model.sha256), isTrue);
        expect(model.bytes, greaterThan(0));
        expect(model.fileName, endsWith('.gguf'));
        expect(model.displayName.trim(), isNotEmpty);
        expect(model.languages.trim(), isNotEmpty);
        expect(model.minRamMb, greaterThan(0));
        expect(model.tier.trim(), isNotEmpty);

        expect(model.sources, isNotEmpty);
        expect(model.sources, hasLength(1));
        final source = model.sources.single;
        expect(source.kind, TranscriptionModelSourceKind.huggingFace);
        expect(source.repo, entry.repo);
        expect(source.path, entry.fileName);
        expect(
          source.url,
          'https://huggingface.co/${entry.repo}/resolve/main/${entry.fileName}',
        );
        expect(model.sourceUrls, <String>[source.url]);
        expect(TranscriptionModelCatalog.byId(model.id), same(model));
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
      ];
      final bannedMirror =
          'hf-'
          'mirror.com';
      final catalogText = <String>[
        for (final model in TranscriptionModelCatalog.models) ...<String>[
          model.id,
          model.displayName,
          model.family,
          model.fileName,
          model.license,
          for (final source in model.sources) source.url,
        ],
        TranscriptionModelCatalog.catalogVersion,
      ].join('\n').toLowerCase();
      for (final needle in bannedModelNames) {
        expect(lower, isNot(contains(needle)));
        expect(catalogText, isNot(contains(needle)));
      }
      expect(lower, isNot(contains(bannedMirror)));
      expect(catalogText, isNot(contains(bannedMirror)));
    });

    test('catalog stays pure data without file, process or network APIs', () {
      final source = File('lib/platform/transcription_model_catalog.dart')
          .readAsStringSync();
      for (final needle in const <String>[
        'dart:io',
        'File(',
        'Directory(',
        'Process.',
        'HttpClient',
        'path_provider',
        'Directory.systemTemp',
      ]) {
        expect(source, isNot(contains(needle)), reason: 'catalog has $needle');
      }
    });
  });

  group('source URL construction', () {
    test('huggingFace source builds the official resolve/main URL', () {
      const source = TranscriptionModelSource.huggingFace(
        repo: 'org/repo',
        path: 'file.gguf',
      );
      expect(
        source.url,
        'https://huggingface.co/org/repo/resolve/main/file.gguf',
      );
      expect(
        source.uri,
        Uri.parse('https://huggingface.co/org/repo/resolve/main/file.gguf'),
      );
      expect(source.kind, TranscriptionModelSourceKind.huggingFace);
      expect(source.revision, 'main');
    });

    test('modelScope source builds the documented resolve URL', () {
      const source = TranscriptionModelSource.modelScope(
        repo: 'org/repo',
        path: 'nested/file.gguf',
      );
      expect(
        source.url,
        'https://modelscope.cn/models/org/repo/resolve/master/nested/file.gguf',
      );
      expect(source.kind, TranscriptionModelSourceKind.modelScope);
      expect(source.revision, 'master');

      const pinnedRevision = TranscriptionModelSource.modelScope(
        repo: 'org/repo',
        path: 'file.gguf',
        revision: 'v1.2.3',
      );
      expect(
        pinnedRevision.url,
        'https://modelscope.cn/models/org/repo/resolve/v1.2.3/file.gguf',
      );
    });

    test('custom source keeps the complete mirror URL', () {
      const source = TranscriptionModelSource.custom(
        url: 'https://mirror.example/models/file.gguf?token=abc',
      );
      expect(source.kind, TranscriptionModelSourceKind.customMirror);
      expect(source.url, 'https://mirror.example/models/file.gguf?token=abc');
      expect(source.repo, isEmpty);
      expect(source.path, isEmpty);
    });

    test('trailing slash in a base URL is normalized', () {
      const source = TranscriptionModelSource.huggingFace(
        repo: 'org/repo',
        path: 'file.gguf',
        baseUrl: 'http://127.0.0.1:8080/',
      );
      expect(
        source.url,
        'http://127.0.0.1:8080/org/repo/resolve/main/file.gguf',
      );
    });
  });
}
