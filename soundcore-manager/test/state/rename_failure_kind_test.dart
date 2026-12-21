// Structured local-rename failures: a file locked by a live take carries
// `BatchRenameFailureKind.recordingInUse` in batch results and throws the
// dedicated single-rename message, while other failures keep `.other`.

import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;
late Directory _filesDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('rename_failure_kind_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AppL10n.apply(const Locale('zh'));
    _filesDir = Directory(
      p.join(_root.root.path, 'rename_files_${DateTime.now().microsecondsSinceEpoch}'),
    );
    await _filesDir.create(recursive: true);
  });

  tearDown(() async {
    AppL10n.apply(const Locale('zh'));
    try {
      if (await _filesDir.exists()) await _filesDir.delete(recursive: true);
    } catch (_) {}
  });

  RecorderController makeController() {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    return c;
  }

  String writeFile(String name, [String content = 'audio-bytes']) {
    final file = File(p.join(_filesDir.path, name));
    file.writeAsStringSync(content, flush: true);
    return file.path;
  }

  test('BatchRenameFailureKind and BatchRenameFailure defaults are stable', () {
    expect(
      BatchRenameFailureKind.values.map((kind) => kind.name).toList(),
      const ['other', 'recordingInUse'],
    );
    const fallback = BatchRenameFailure(
      path: '/tmp/a.wav',
      label: 'New',
      reason: '文件不存在',
    );
    expect(fallback.kind, BatchRenameFailureKind.other);
    const locked = BatchRenameFailure(
      path: '/tmp/a.wav',
      label: 'New',
      reason: '录音正在使用',
      kind: BatchRenameFailureKind.recordingInUse,
    );
    expect(locked.kind, BatchRenameFailureKind.recordingInUse);
  });

  test('batch rename reports recordingInUse for a live take and other '
      'categories for conflicts and missing files', () async {
    final c = makeController();
    const lockedId = 1783917054;
    final locked = writeFile('${lockedId}_Live.wav');
    final good = writeFile('1783917055_Good.wav');
    final conflict = writeFile('1783917056_Conflict.wav');
    writeFile('1783917056_Taken.wav', 'existing-target');
    final missing = p.join(_filesDir.path, '1783917057_Missing.wav');

    c
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: lockedId,
      )
      ..exportedPaths = [locked, good, conflict];

    final outcome = await c.renameLocalExports([
      (path: locked, label: 'RenamedLive'),
      (path: good, label: 'RenamedGood'),
      (path: conflict, label: 'Taken'),
      (path: missing, label: 'Nothing'),
    ]);

    expect(outcome.renamed, 1);
    expect(outcome.failed, hasLength(3));

    final byPath = {for (final failure in outcome.failed) failure.path: failure};

    final lockedFailure = byPath[locked]!;
    expect(lockedFailure.kind, BatchRenameFailureKind.recordingInUse);
    expect(lockedFailure.reason, '录音正在使用');
    expect(lockedFailure.label, 'RenamedLive');
    expect(File(locked).existsSync(), isTrue);
    expect(File(p.join(_filesDir.path, '${lockedId}_RenamedLive.wav')).existsSync(), isFalse);

    final conflictFailure = byPath[conflict]!;
    expect(conflictFailure.kind, BatchRenameFailureKind.other);
    expect(conflictFailure.reason, '同名文件已存在');
    expect(File(conflict).existsSync(), isTrue);

    final missingFailure = byPath[missing]!;
    expect(missingFailure.kind, BatchRenameFailureKind.other);
    expect(missingFailure.reason, '文件不存在');

    final renamed = p.join(_filesDir.path, '1783917055_RenamedGood.wav');
    expect(File(good).existsSync(), isFalse);
    expect(File(renamed).existsSync(), isTrue);
    expect(outcome.newPaths, [renamed]);
    expect(outcome.failed.any((f) => f.path == good), isFalse);
  });

  test('a batch item with an invalid label stays in the other category',
      () async {
    final c = makeController();
    final path = writeFile('1783917060_Valid.wav');
    c.exportedPaths = [path];

    final outcome = await c.renameLocalExports([
      (path: path, label: 'bad/name'),
    ]);

    expect(outcome.failed, hasLength(1));
    expect(outcome.failed.single.kind, BatchRenameFailureKind.other);
    expect(outcome.failed.single.reason, contains('文件名不能包含'));
    expect(File(path).existsSync(), isTrue);
  });

  test('single rename of a live-take file throws the dedicated save-first message',
      () async {
    final c = makeController();
    const lockedId = 1783917061;
    final locked = writeFile('${lockedId}_Live.wav');
    c
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: lockedId,
      )
      ..exportedPaths = [locked];

    await expectLater(
      c.renameLocalExport(locked, 'Renamed'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '录音保存后再试',
        ),
      ),
    );
    expect(File(locked).existsSync(), isTrue);
    expect(
      File(p.join(_filesDir.path, '${lockedId}_Renamed.wav')).existsSync(),
      isFalse,
    );
    expect(c.exportedPaths, [locked]);
  });

  test('single rename keeps the original failure text for non-lock failures',
      () async {
    final c = makeController();
    final conflict = writeFile('1783917062_Conflict.wav');
    writeFile('1783917062_Taken.wav', 'existing');
    final missing = p.join(_filesDir.path, '1783917063_Missing.wav');
    c.exportedPaths = [conflict];

    await expectLater(
      c.renameLocalExport(conflict, 'Taken'),
      throwsA(
        isA<StateError>().having((error) => error.message, 'message', '同名文件已存在'),
      ),
    );
    await expectLater(
      c.renameLocalExport(missing, 'New'),
      throwsA(
        isA<StateError>().having((error) => error.message, 'message', '文件不存在'),
      ),
    );
    expect(File(conflict).existsSync(), isTrue);
  });

  test('recording-in-use rename failures follow the active locale while '
      'keeping their structured kind', () async {
    AppL10n.apply(const Locale('en'));
    final en = lookupAppLocalizations(const Locale('en'));
    final c = makeController();
    const lockedId = 1783917064;
    final locked = writeFile('${lockedId}_Live.wav');
    c
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: lockedId,
      )
      ..exportedPaths = [locked];

    await expectLater(
      c.renameLocalExport(locked, 'Renamed'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          en.errorSaveThenRetry,
        ),
      ),
    );

    final outcome = await c.renameLocalExports([
      (path: locked, label: 'Renamed'),
    ]);
    expect(outcome.renamed, 0);
    expect(outcome.failed, hasLength(1));
    expect(outcome.failed.single.kind, BatchRenameFailureKind.recordingInUse);
    expect(outcome.failed.single.reason, en.errorRecordingInUse);
    expect(outcome.failed.single.reason, isNot('录音正在使用'));
    expect(File(locked).existsSync(), isTrue);
  });

  test('renameLocalExportCore keeps the two-field record return type',
      () async {
    final c = makeController();
    const id = 1783917065;
    final path = writeFile('${id}_Old.wav');
    c.exportedPaths = [path];

    final ({String? newPath, String? failure}) result =
        await c.renameLocalExportCore(path, 'New', persist: true);
    expect(result.failure, isNull);
    expect(result.newPath, p.join(_filesDir.path, '${id}_New.wav'));
    expect(File(result.newPath!).existsSync(), isTrue);
    expect(File(path).existsSync(), isFalse);
  });
}
