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

  group('AppPaths transcription model directory layout', () {
    test(
      'resolves model/, manifest, .staging and .trash without creating them',
      () async {
        final modelsDir = await AppPaths.transcriptionModelsDirectory();
        expect(
          modelsDir.path,
          p.join(sandbox.path, 'AnkerRecorder', 'transcription-models'),
        );
        expect(await modelsDir.exists(), isFalse);

        const runId = 'run-1730000000000000-0';
        const stamp = '1730000000000';
        for (final model in TranscriptionModelCatalog.models) {
          final dir = await AppPaths.transcriptionModelDirectory(model.id);
          final ready = await AppPaths.transcriptionModelReadyDirectory(
            model.id,
          );
          final manifest = await AppPaths.transcriptionModelManifestFile(
            model.id,
          );
          final stagingRoot =
              await AppPaths.transcriptionModelStagingRootDirectory(model.id);
          final staging = await AppPaths.transcriptionModelStagingDirectory(
            model.id,
            runId,
          );
          final trashRoot = await AppPaths.transcriptionModelTrashRootDirectory(
            model.id,
          );
          final trash = await AppPaths.transcriptionModelTrashDirectory(
            model.id,
            stamp,
          );

          expect(dir.path, p.join(modelsDir.path, model.id));
          expect(ready.path, p.join(dir.path, 'model'));
          expect(manifest.path, p.join(dir.path, 'manifest.json'));
          expect(stagingRoot.path, p.join(dir.path, '.staging'));
          expect(staging.path, p.join(stagingRoot.path, runId));
          expect(trashRoot.path, p.join(dir.path, '.trash'));
          expect(trash.path, p.join(trashRoot.path, stamp));
          expect(p.isWithin(modelsDir.path, ready.path), isTrue);
          expect(p.isWithin(modelsDir.path, manifest.path), isTrue);
          expect(p.isWithin(modelsDir.path, staging.path), isTrue);
          expect(p.isWithin(modelsDir.path, trash.path), isTrue);

          for (final file in model.files) {
            final content = await AppPaths.transcriptionModelContentFile(
              model.id,
              file.path,
            );
            expect(
              content.path,
              p.joinAll(<String>[ready.path, ...file.path.split('/')]),
            );
            expect(p.isWithin(ready.path, content.path), isTrue);

            final staged = await AppPaths.transcriptionModelStagingFile(
              model.id,
              runId,
              file.path,
            );
            final stagedPart = await AppPaths.transcriptionModelStagingPartFile(
              model.id,
              runId,
              file.path,
            );
            expect(
              staged.path,
              p.joinAll(<String>[staging.path, ...file.path.split('/')]),
            );
            expect(stagedPart.path, '${staged.path}.part');
            expect(p.isWithin(staging.path, staged.path), isTrue);
            expect(p.isWithin(staging.path, stagedPart.path), isTrue);
          }

          for (final entity in <String>[
            dir.path,
            ready.path,
            manifest.path,
            stagingRoot.path,
            staging.path,
            trashRoot.path,
            trash.path,
          ]) {
            expect(
              await FileSystemEntity.type(entity),
              FileSystemEntityType.notFound,
              reason: entity,
            );
          }
        }

        final rootTrash = await AppPaths.transcriptionModelsTrashDirectory();
        expect(rootTrash.path, p.join(modelsDir.path, '.trash'));
        final rootTrashEntry =
            await AppPaths.transcriptionModelsTrashEntryDirectory(
              'qwen3-asr-0.6b-8bit-1730000000000000',
            );
        expect(
          rootTrashEntry.path,
          p.join(rootTrash.path, 'qwen3-asr-0.6b-8bit-1730000000000000'),
        );
        expect(
          Directory(p.join(sandbox.path, 'AnkerRecorder')).existsSync(),
          isFalse,
        );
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
        'a/b/c',
      ]) {
        await expectLater(
          AppPaths.transcriptionModelDirectory(bad),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelReadyDirectory(bad),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelManifestFile(bad),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelContentFile(bad, 'config.json'),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelFile(bad, 'model.gguf'),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelStagingRootDirectory(bad),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelStagingDirectory(bad, 'run-1'),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelTrashRootDirectory(bad),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelTrashDirectory(bad, 'stamp-1'),
          throwsArgumentError,
          reason: 'modelId=$bad',
        );
      }
    });

    test(
      'accepts catalog and dotted modelIds within the models root',
      () async {
        final modelsDir = await AppPaths.transcriptionModelsDirectory();
        for (final model in TranscriptionModelCatalog.models) {
          final dir = await AppPaths.transcriptionModelDirectory(model.id);
          expect(p.isWithin(modelsDir.path, dir.path), isTrue);
          expect(p.dirname(dir.path), modelsDir.path);
        }
        final dotted = await AppPaths.transcriptionModelDirectory('a..b-c_d');
        expect(p.dirname(dotted.path), modelsDir.path);
        expect(p.basename(dotted.path), 'a..b-c_d');
      },
    );

    test('rejects unsafe runIds and trash entry names', () async {
      for (final bad in const <String>[
        '',
        '.',
        '..',
        '../escape',
        'nested/run',
        r'nested\run',
        '/absolute',
        'has space',
        '.hidden',
        'manifest.json',
        'manifest.json.tmp',
        'run\u0000',
      ]) {
        await expectLater(
          AppPaths.transcriptionModelStagingDirectory(
            'qwen3-asr-0.6b-8bit',
            bad,
          ),
          throwsArgumentError,
          reason: 'runId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelStagingFile(
            'qwen3-asr-0.6b-8bit',
            bad,
            'config.json',
          ),
          throwsArgumentError,
          reason: 'runId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelStagingPartFile(
            'qwen3-asr-0.6b-8bit',
            bad,
            'config.json',
          ),
          throwsArgumentError,
          reason: 'runId=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelTrashDirectory('qwen3-asr-0.6b-8bit', bad),
          throwsArgumentError,
          reason: 'stamp=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelsTrashEntryDirectory(bad),
          throwsArgumentError,
          reason: 'entry=$bad',
        );
      }
      final runDir = await AppPaths.transcriptionModelStagingDirectory(
        'qwen3-asr-0.6b-8bit',
        'run-1730000000000000-0',
      );
      expect(p.basename(runDir.path), 'run-1730000000000000-0');
      final trashEntry = await AppPaths.transcriptionModelsTrashEntryDirectory(
        'a..b-c_d',
      );
      expect(p.basename(trashEntry.path), 'a..b-c_d');
    });

    test('legacy single-segment fileName helpers stay validated', () async {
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
          AppPaths.transcriptionModelFile('glm-asr-nano-2512-4bit', bad),
          throwsArgumentError,
          reason: 'fileName=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelPartFile('glm-asr-nano-2512-4bit', bad),
          throwsArgumentError,
          reason: 'fileName=$bad',
        );
      }

      final modelsDir = await AppPaths.transcriptionModelsDirectory();
      final legacy = await AppPaths.transcriptionModelFile(
        'glm-asr-nano-2512-4bit',
        'Qwen3-ASR-0.6B-Q4_K_M.gguf',
      );
      expect(
        legacy.path,
        p.join(
          modelsDir.path,
          'glm-asr-nano-2512-4bit',
          'Qwen3-ASR-0.6B-Q4_K_M.gguf',
        ),
      );
      final part = await AppPaths.transcriptionModelPartFile(
        'glm-asr-nano-2512-4bit',
        'Qwen3-ASR-0.6B-Q4_K_M.gguf',
      );
      expect(part.path, '${legacy.path}.part');
      expect(p.isWithin(modelsDir.path, legacy.path), isTrue);
    });

    test('rejects unsafe multi-segment relative paths', () async {
      const modelId = 'cohere-transcribe-2.0-nano-8bit';
      for (final bad in const <String>[
        '',
        '.',
        '..',
        '../escape',
        'a/../b',
        'a/./b',
        './a',
        '.hidden',
        'a/.hidden',
        '/absolute',
        'trailing/',
        'double//segment',
        r'back\slash',
        r'a\..\b',
        'has space.json',
        'bad:name.json',
        'bad?name.json',
        'a/b\u0000c',
        'a/b\nc',
      ]) {
        expect(
          AppPaths.isSafeTranscriptionModelRelativePath(bad),
          isFalse,
          reason: 'path=$bad',
        );
        expect(
          () => AppPaths.validateTranscriptionModelRelativePath(bad),
          throwsArgumentError,
          reason: 'path=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelContentFile(modelId, bad),
          throwsArgumentError,
          reason: 'content=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelStagingFile(modelId, 'run-1', bad),
          throwsArgumentError,
          reason: 'staging=$bad',
        );
        await expectLater(
          AppPaths.transcriptionModelStagingPartFile(modelId, 'run-1', bad),
          throwsArgumentError,
          reason: 'part=$bad',
        );
      }
    });

    test('accepts safe nested paths and enforces the path length bound', () {
      for (final good in const <String>[
        'config.json',
        'model.safetensors',
        'model.safetensors.index.json',
        'alignment_tokenizer/tokenizer.json',
        'alignment_tokenizer/tokenizer_config.json',
        'a/b/c-d_e.0.json',
        'A..b-c_d',
      ]) {
        expect(
          AppPaths.isSafeTranscriptionModelRelativePath(good),
          isTrue,
          reason: good,
        );
        expect(
          () => AppPaths.validateTranscriptionModelRelativePath(good),
          returnsNormally,
          reason: good,
        );
      }

      final longSegment = 'a' * 128;
      final exactlyMaxPath = <String>[
        longSegment,
        longSegment,
        longSegment,
        longSegment,
        longSegment,
        longSegment,
        longSegment,
        'b' * 121,
      ].join('/');
      expect(exactlyMaxPath.length, 1024);
      expect(
        AppPaths.isSafeTranscriptionModelRelativePath(exactlyMaxPath),
        isTrue,
      );
      final tooLongPath = '${exactlyMaxPath}c';
      expect(tooLongPath.length, 1025);
      expect(
        AppPaths.isSafeTranscriptionModelRelativePath(tooLongPath),
        isFalse,
      );
      expect(AppPaths.isSafeTranscriptionModelRelativePath('a' * 129), isFalse);
      expect(
        AppPaths.isSafeTranscriptionModelRelativePath(
          '${'a' * 128}/${'b' * 128}',
        ),
        isTrue,
      );
    });

    test(
      'resolves nested content and staging paths under the right roots',
      () async {
        const modelId = 'cohere-transcribe-2.0-nano-8bit';
        const relativePath = 'alignment_tokenizer/tokenizer.json';
        final ready = await AppPaths.transcriptionModelReadyDirectory(modelId);
        final content = await AppPaths.transcriptionModelContentFile(
          modelId,
          relativePath,
        );
        expect(
          content.path,
          p.join(ready.path, 'alignment_tokenizer', 'tokenizer.json'),
        );
        expect(p.isWithin(ready.path, content.path), isTrue);
        expect(await content.parent.exists(), isFalse);

        final staging = await AppPaths.transcriptionModelStagingDirectory(
          modelId,
          'run-1',
        );
        final staged = await AppPaths.transcriptionModelStagingFile(
          modelId,
          'run-1',
          relativePath,
        );
        final part = await AppPaths.transcriptionModelStagingPartFile(
          modelId,
          'run-1',
          relativePath,
        );
        expect(
          staged.path,
          p.join(staging.path, 'alignment_tokenizer', 'tokenizer.json'),
        );
        expect(part.path, '${staged.path}.part');
        expect(p.isWithin(staging.path, staged.path), isTrue);
        expect(await staged.parent.exists(), isFalse);
      },
    );
  });

  group('AppPaths ownership of model paths', () {
    test('store delegates path resolution and validation to AppPaths', () {
      final store = File('lib/platform/transcription_model_store.dart')
          .readAsStringSync();
      for (final getter in const <String>[
        'AppPaths.transcriptionModelDirectory',
        'AppPaths.transcriptionModelReadyDirectory',
        'AppPaths.transcriptionModelContentFile',
        'AppPaths.transcriptionModelManifestFile',
        'AppPaths.transcriptionModelStagingRootDirectory',
        'AppPaths.transcriptionModelTrashRootDirectory',
        'AppPaths.transcriptionModelTrashDirectory',
        'AppPaths.transcriptionModelsDirectory',
        'AppPaths.transcriptionModelsTrashDirectory',
        'AppPaths.transcriptionModelsTrashEntryDirectory',
        'AppPaths.isSafeTranscriptionModelRelativePath',
        'AppPaths.validateTranscriptionModelRelativePath',
      ]) {
        expect(store, contains(getter), reason: getter);
      }
      // Deterministic per-model staging no longer uses legacy per-run
      // staging directory helpers.
      expect(
        store,
        isNot(contains('transcriptionModelStagingDirectory(')),
        reason: 'staging is deterministic per model and has no runId',
      );
      expect(store, isNot(contains('package:path_provider')));
      expect(store, isNot(contains('getApplicationSupportDirectory')));
      expect(store, isNot(contains('Directory.systemTemp')));
      expect(store, isNot(contains('getTemporaryDirectory')));
      expect(store, isNot(contains('getApplicationDocumentsDirectory')));
    });

    test('platform files never resolve platform directories directly', () {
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

    test('app_paths owns the multi-file transcription-models layout names', () {
      final appPaths = File('lib/platform/app_paths.dart').readAsStringSync();
      for (final token in const <String>[
        "'transcription-models'",
        "'manifest.json'",
        "'manifest.json.tmp'",
        "'model'",
        "'.staging'",
        "'.trash'",
      ]) {
        expect(appPaths, contains(token), reason: token);
      }
      expect(appPaths, isNot(contains('FileMode.append')));
      expect(appPaths, isNot(contains('.gguf')));
      for (final model in TranscriptionModelCatalog.models) {
        for (final file in model.files) {
          expect(
            appPaths,
            isNot(contains(file.path)),
            reason: '${model.id}: ${file.path}',
          );
          expect(
            appPaths,
            isNot(contains(file.sha256)),
            reason: '${model.id}: ${file.path}',
          );
        }
      }
    });
  });
}
