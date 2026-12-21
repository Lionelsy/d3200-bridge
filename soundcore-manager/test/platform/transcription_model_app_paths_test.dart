import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory sandbox;
  Directory? savedRoot;
  Directory? savedFallback;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('anker_model_paths_');
    savedRoot = AppPaths.debugRootOverride;
    savedFallback = AppPaths.debugFallbackRoot;
    AppPaths.debugRootOverride = sandbox;
  });

  tearDown(() async {
    AppPaths.debugRootOverride = savedRoot;
    AppPaths.debugFallbackRoot = savedFallback;
    try {
      await sandbox.delete(recursive: true);
    } catch (_) {}
  });

  group('AppPaths transcription model getters', () {
    test(
      'resolve the documented layout without creating directories',
      () async {
        final modelsDir = await AppPaths.transcriptionModelsDirectory();
        expect(
          modelsDir.path,
          p.join(sandbox.path, 'AnkerRecorder', 'transcription-models'),
        );
        expect(await modelsDir.exists(), isFalse);

        for (final model in TranscriptionModelCatalog.models) {
          final dir = await AppPaths.transcriptionModelDirectory(model.id);
          final file = await AppPaths.transcriptionModelFile(
            model.id,
            model.fileName,
          );
          final part = await AppPaths.transcriptionModelPartFile(
            model.id,
            model.fileName,
          );
          final manifest = await AppPaths.transcriptionModelManifestFile(
            model.id,
          );

          expect(dir.path, p.join(modelsDir.path, model.id));
          expect(file.path, p.join(dir.path, model.fileName));
          expect(part.path, '${file.path}.part');
          expect(manifest.path, p.join(dir.path, 'manifest.json'));
          expect(p.isWithin(modelsDir.path, dir.path), isTrue);
          expect(p.isWithin(modelsDir.path, file.path), isTrue);
          expect(p.isWithin(modelsDir.path, part.path), isTrue);
          expect(p.isWithin(modelsDir.path, manifest.path), isTrue);
          expect(await dir.exists(), isFalse);
          expect(await file.exists(), isFalse);
          expect(await part.exists(), isFalse);
          expect(await manifest.exists(), isFalse);
        }
      },
    );

    test('rejects path traversal and unsafe segments for modelId', () async {
      for (final bad in const <String>[
        '',
        '.',
        '..',
        '../escape',
        'nested/dir',
        r'nested\dir',
        '/absolute',
        'curve/../id',
        'has space',
        '.hidden',
        'manifest.json',
        'manifest.json.tmp',
        'id\u0000null',
        'id\nnewline',
      ]) {
        await expectLater(
          AppPaths.transcriptionModelDirectory(bad),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelManifestFile(bad),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelFile(bad, 'model.gguf'),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
      }
    });

    test('rejects path traversal and unsafe segments for fileName', () async {
      for (final bad in const <String>[
        '',
        '.',
        '..',
        '../escape.gguf',
        'nested/file.gguf',
        r'nested\file.gguf',
        '/absolute.gguf',
        'has space.gguf',
        '.hidden.gguf',
        'manifest.json',
        'manifest.json.tmp',
        'model.gguf\u0000',
        'model.gguf\n',
      ]) {
        await expectLater(
          AppPaths.transcriptionModelFile('qwen3-asr-0.6b-q4km', bad),
          throwsArgumentError,
          reason: 'fileName=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelPartFile('qwen3-asr-0.6b-q4km', bad),
          throwsArgumentError,
          reason: 'fileName=$bad',
        );
      }
    });

    test(
      'accepts catalog ids and file names with dots, dashes and case',
      () async {
        final file = await AppPaths.transcriptionModelFile(
          'qwen3-asr-0.6b-q4km',
          'Qwen3-ASR-0.6B-Q4_K_M.gguf',
        );
        expect(file.path, endsWith('Qwen3-ASR-0.6B-Q4_K_M.gguf'));

        final safe = await AppPaths.transcriptionModelFile(
          'a..b-c_d',
          'x.y-z_0.gguf',
        );
        final modelsDir = await AppPaths.transcriptionModelsDirectory();
        expect(p.isWithin(modelsDir.path, safe.path), isTrue);
      },
    );
  });

  group('AppPaths ownership of model paths', () {
    test('store delegates path resolution to AppPaths', () {
      final store = File('lib/platform/transcription_model_store.dart')
          .readAsStringSync();
      for (final getter in const <String>[
        'AppPaths.transcriptionModelDirectory',
        'AppPaths.transcriptionModelFile',
        'AppPaths.transcriptionModelPartFile',
        'AppPaths.transcriptionModelManifestFile',
      ]) {
        expect(store, contains(getter));
      }
      expect(store, isNot(contains('package:path_provider')));
      expect(store, isNot(contains('getApplicationSupportDirectory')));
      expect(store, isNot(contains('Directory.systemTemp')));
      expect(store, isNot(contains('getTemporaryDirectory')));
      expect(store, isNot(contains('getApplicationDocumentsDirectory')));
    });

    test('new platform files never resolve platform directories directly', () {
      final sources = <String>[
        'lib/platform/transcription_model_catalog.dart',
        'lib/platform/transcription_model_store.dart',
        'lib/platform/model_transfer.dart',
      ];
      for (final path in sources) {
        final source = File(path).readAsStringSync();
        for (final token in const <String>[
          'Directory.systemTemp',
          'getApplicationDocumentsDirectory',
          'getApplicationSupportDirectory',
          'getTemporaryDirectory',
          'package:path_provider/path_provider.dart',
        ]) {
          expect(source, isNot(contains(token)), reason: '$path has $token');
        }
      }
    });

    test('app_paths owns the transcription-models layout name', () {
      final appPaths = File('lib/platform/app_paths.dart').readAsStringSync();
      expect(appPaths, contains("'transcription-models'"));
      expect(appPaths, contains("'manifest.json'"));
      expect(appPaths, isNot(contains('FileMode.append')));
      for (final catalog in TranscriptionModelCatalog.models) {
        expect(appPaths, isNot(contains(catalog.fileName)));
      }
    });
  });
}
