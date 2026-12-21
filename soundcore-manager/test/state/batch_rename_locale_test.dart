// Batch rename failure reasons and summaries are produced in the active
// locale while the structured failure kind and filesystem behavior stay the
// same.

import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  late Directory directory;
  late RecorderController controller;

  setUp(() async {
    AppL10n.apply(const Locale('zh'));
    directory = await Directory.systemTemp.createTemp('batch_rename_locale_');
    controller = RecorderController(loadPersistedState: false);
  });

  tearDown(() async {
    controller.dispose();
    AppL10n.apply(const Locale('zh'));
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  File export(String name, [String content = 'audio']) =>
      File(p.join(directory.path, name))..writeAsStringSync(content);

  test('zh batch failures keep the legacy reasons and summary', () async {
    final conflict = export('1783918001_Conflict.wav');
    export('1783918001_Taken.wav', 'existing');
    final missing = p.join(directory.path, '1783918002_Missing.wav');
    final invalid = export('1783918003_Invalid.wav');
    const lockedId = 1783918004;
    final locked = export('${lockedId}_Live.wav');
    controller
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: lockedId,
      )
      ..exportedPaths = [conflict.path, invalid.path, locked.path];

    final outcome = await controller.renameLocalExports([
      (path: conflict.path, label: 'Taken'),
      (path: missing, label: 'Nothing'),
      (path: invalid.path, label: 'bad/name'),
      (path: locked.path, label: 'Renamed'),
    ]);

    expect(outcome.renamed, 0);
    expect(outcome.failed, hasLength(4));
    final byPath = {for (final failure in outcome.failed) failure.path: failure};
    expect(byPath[conflict.path]!.reason, '同名文件已存在');
    expect(byPath[missing]!.reason, '文件不存在');
    expect(byPath[invalid.path]!.reason, contains('文件名不能包含'));
    expect(byPath[locked.path]!.reason, '录音正在使用');
    expect(byPath[locked.path]!.kind, BatchRenameFailureKind.recordingInUse);
    expect(controller.statusMessage, '4 个失败');
    expect(controller.statusMessage, M.renameFailed(4).text(zh));
    expect(controller.errorMessage, contains('同名文件已存在'));
    expect(controller.errorMessage, contains('文件不存在'));
    expect(File(conflict.path).existsSync(), isTrue);
    expect(File(locked.path).existsSync(), isTrue);
  });

  test('en batch failures use generated copy without old-language mixing',
      () async {
    final conflict = export('1783918101_Conflict.wav');
    export('1783918101_Taken.wav', 'existing');
    final missing = p.join(directory.path, '1783918102_Missing.wav');
    final invalid = export('1783918103_Invalid.wav');
    const lockedId = 1783918104;
    final locked = export('${lockedId}_Live.wav');
    controller
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: lockedId,
      )
      ..exportedPaths = [conflict.path, invalid.path, locked.path];

    AppL10n.apply(const Locale('en'));
    final outcome = await controller.renameLocalExports([
      (path: conflict.path, label: 'Taken'),
      (path: missing, label: 'Nothing'),
      (path: invalid.path, label: 'bad/name'),
      (path: locked.path, label: 'Renamed'),
    ]);

    expect(outcome.renamed, 0);
    expect(outcome.failed, hasLength(4));
    final byPath = {for (final failure in outcome.failed) failure.path: failure};
    expect(byPath[conflict.path]!.reason, en.batchRenameFileExists);
    expect(byPath[conflict.path]!.reason, isNot('同名文件已存在'));
    expect(byPath[missing]!.reason, en.errorFileNotFound);
    expect(byPath[invalid.path]!.reason, en.exportLabelInvalidChars);
    expect(byPath[locked.path]!.reason, en.errorRecordingInUse);
    expect(byPath[locked.path]!.kind, BatchRenameFailureKind.recordingInUse);

    expect(controller.statusMessage, en.statusRenameSummaryFailed(4));
    expect(controller.statusMessage, M.renameFailed(4).text(en));
    expect(controller.errorMessage, isNotNull);
    for (final failure in outcome.failed) {
      final line = en.errorFileFailureLine(
        p.basename(failure.path),
        failure.reason,
      );
      expect(controller.errorMessage, contains(line));
      expect(_cjk.hasMatch(line), isFalse, reason: line);
    }
    expect(_cjk.hasMatch(controller.errorMessage!), isFalse);
    expect(File(conflict.path).existsSync(), isTrue);
    expect(File(locked.path).existsSync(), isTrue);
  });

  test('en single rename and blocked batch follow the active locale', () async {
    const lockedId = 1783918201;
    final locked = export('${lockedId}_Live.wav');
    controller
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: lockedId,
      )
      ..exportedPaths = [locked.path];

    AppL10n.apply(const Locale('en'));
    await expectLater(
      controller.renameLocalExport(locked.path, 'Renamed'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          en.errorSaveThenRetry,
        ),
      ),
    );

    AppL10n.apply(const Locale('zh'));
    final zhBlocked = await controller.renameLocalExports([
      (path: locked.path, label: 'Renamed'),
    ]);
    expect(zhBlocked.failed.single.reason, zh.errorRecordingInUse);

    AppL10n.apply(const Locale('en'));
    final enBlocked = await controller.renameLocalExports([
      (path: locked.path, label: 'Renamed'),
    ]);
    expect(enBlocked.failed.single.reason, en.errorRecordingInUse);
    expect(enBlocked.failed.single.kind, BatchRenameFailureKind.recordingInUse);
    expect(File(locked.path).existsSync(), isTrue);
  });
}
