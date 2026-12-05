// P0-6: local renames keep the recording id prefix, never replace a different
// file, and treat a case-only rename of the same inode as the single allowed
// "target exists" exception.

import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late RecorderController controller;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('rename_no_replace_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    controller = RecorderController(loadPersistedState: false);
  });

  tearDown(() async {
    controller.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  test('an existing different target is reported, never overwritten', () async {
    final source = File('${directory.path}/1783917051_Old.wav')
      ..writeAsStringSync('source-bytes');
    final existing = File('${directory.path}/1783917051_New.wav')
      ..writeAsStringSync('target-bytes');
    controller.exportedPaths = [source.path];

    final result = await controller.renameLocalExportCore(source.path, 'New');

    expect(result.newPath, isNull);
    expect(result.failure, '同名文件已存在');
    expect(source.readAsStringSync(), 'source-bytes');
    expect(existing.readAsStringSync(), 'target-bytes');
    expect(controller.exportedPaths, [source.path]);
    // The failed attempt must not leave a placeholder behind.
    expect(directory.listSync().whereType<File>(), hasLength(2));
  });

  test('a hard link under another name stays a conflict', () async {
    final source = File('${directory.path}/1783917053_Meeting.wav')
      ..writeAsStringSync('audio');
    final hardLinkPath = '${directory.path}/1783917053_Other.wav';
    final link = Process.runSync('ln', [source.path, hardLinkPath]);
    if (link.exitCode != 0) {
      markTestSkipped('hard links are unavailable in this environment');
      return;
    }
    // Same inode, different base name: renaming onto it would be a no-op that
    // silently leaves the source name in place, so it must be rejected.
    expect(FileSystemEntity.identicalSync(source.path, hardLinkPath), isTrue);
    controller.exportedPaths = [source.path];

    final result = await controller.renameLocalExportCore(source.path, 'Other');

    expect(result.newPath, isNull);
    expect(result.failure, '同名文件已存在');
    expect(source.readAsStringSync(), 'audio');
    expect(File(hardLinkPath).readAsStringSync(), 'audio');
    expect(controller.exportedPaths, [source.path]);
  });

  test('case-only rename succeeds when both names share one inode', () async {
    final probe = File('${directory.path}/CaseProbe.tmp')
      ..writeAsStringSync('probe');
    final caseInsensitive = File(
      '${directory.path}/caseprobe.tmp',
    ).existsSync();
    expect(probe.existsSync(), isTrue);
    if (!caseInsensitive) {
      markTestSkipped('requires the default case-insensitive APFS volume');
      return;
    }

    final source = File('${directory.path}/1783917052_Meeting.wav')
      ..writeAsStringSync('audio');
    controller.exportedPaths = [source.path];

    final result = await controller.renameLocalExportCore(
      source.path,
      'meeting',
    );

    expect(result.failure, isNull);
    expect(result.newPath, '${directory.path}/1783917052_meeting.wav');
    expect(
      await FileSystemEntity.identical(source.path, result.newPath!),
      isTrue,
      reason: 'a case-only rename must stay the same inode',
    );
    expect(File(result.newPath!).readAsStringSync(), 'audio');
    expect(controller.exportedPaths, [result.newPath]);
  });

  test('invalid labels fail with the exact validateLabel copy', () async {
    final source = File('${directory.path}/1783917053_Valid.wav')
      ..writeAsStringSync('audio');
    controller.exportedPaths = [source.path];

    final cases = <(String, String)>[
      ('', '请输入文件名'),
      ('   ', '请输入文件名'),
      ('a' * 101, '文件名不能超过 100 个字符'),
      ('bad/name', '文件名不能包含 \\ / : * ? " < > |'),
      ('bad\x01name', '文件名不能包含 \\ / : * ? " < > |'),
    ];
    for (final (label, expected) in cases) {
      expect(ExportCatalog.validateLabel(label), expected);
      await expectLater(
        controller.renameLocalExportCore(source.path, label),
        throwsA(
          isA<ArgumentError>().having(
            (error) => error.message,
            'message',
            expected,
          ),
        ),
        reason: 'core and validateLabel must share the same source',
      );
    }

    // 100 UTF-16 code units is still allowed (no rune recount).
    expect(ExportCatalog.validateLabel('a' * 100), isNull);
    expect(ExportCatalog.validateLabel('正常名称'), isNull);
    expect(source.existsSync(), isTrue);
  });

  test('a file owned by a live take is refused', () async {
    final source = File('${directory.path}/1783917054_Live.wav')
      ..writeAsStringSync('audio');
    controller
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: 1783917054,
      )
      ..exportedPaths = [source.path];

    final result = await controller.renameLocalExportCore(source.path, 'New');

    expect(result.newPath, isNull);
    expect(result.failure, '录音正在使用');
    expect(source.existsSync(), isTrue);
    expect(File('${directory.path}/1783917054_New.wav').existsSync(), isFalse);
    expect(controller.exportedPaths, [source.path]);
  });

  test('a missing source reports 文件不存在', () async {
    final missing = '${directory.path}/1783917055_Missing.wav';

    final result = await controller.renameLocalExportCore(missing, 'New');

    expect(result.newPath, isNull);
    expect(result.failure, '文件不存在');
  });

  test(
    'two sources racing for one target: exactly one wins, nothing is replaced',
    () async {
      // Same fileId + same folder = same target name; this is the only way two
      // different local sources can compete for one no-replace target.
      final first = File('${directory.path}/1783917061_Old.wav')
        ..writeAsStringSync('alpha');
      final second = File('${directory.path}/1783917061_Other.wav')
        ..writeAsStringSync('beta');
      controller.exportedPaths = [first.path, second.path];
      final target = '${directory.path}/1783917061_Same.wav';

      final results = await Future.wait([
        controller.renameLocalExportCore(first.path, 'Same'),
        controller.renameLocalExportCore(second.path, 'Same'),
      ]);

      final winnerIndex = results.indexWhere((item) => item.failure == null);
      expect(
        results.where((item) => item.failure == null),
        hasLength(1),
        reason: 'the exclusive reservation must let exactly one rename through',
      );
      expect(winnerIndex, isNot(-1));
      final loser = winnerIndex == 0 ? second : first;
      final loserBytes = winnerIndex == 0 ? 'beta' : 'alpha';
      final winnerBytes = winnerIndex == 0 ? 'alpha' : 'beta';

      expect(results[1 - winnerIndex].failure, '同名文件已存在');
      expect(results[winnerIndex].newPath, target);
      // The loser is untouched at its original path...
      expect(loser.existsSync(), isTrue);
      expect(loser.readAsStringSync(), loserBytes);
      // ...and the target holds the winner's bytes, never a mix/overwrite.
      expect(File(target).readAsStringSync(), winnerBytes);
      expect(
        directory.listSync().whereType<File>(),
        hasLength(2),
        reason: 'no source or reservation placeholder is left behind',
      );
    },
  );

  test(
    'a target name taken by a dangling symlink is a conflict, not an IO error',
    () async {
      final source = File('${directory.path}/1783917063_Old.wav')
        ..writeAsStringSync('audio');
      final target = '${directory.path}/1783917063_New.wav';
      // exists() follows the link and reports false; create(exclusive: true)
      // still fails EEXIST on the link itself. That is the exclusive
      // reservation branch, not an IO failure.
      Link(target).createSync('${directory.path}/missing.wav');
      controller.exportedPaths = [source.path];

      final result = await controller.renameLocalExportCore(source.path, 'New');

      expect(result.newPath, isNull);
      expect(result.failure, '同名文件已存在');
      expect(source.readAsStringSync(), 'audio');
      expect(Link(target).existsSync(), isTrue);
    },
  );

  test(
    'a non-EEXIST filesystem failure is not reported as a name conflict',
    () async {
      final locked = Directory('${directory.path}/locked')..createSync();
      final source = File('${locked.path}/1783917062_Source.wav')
        ..writeAsStringSync('source-bytes');
      controller.exportedPaths = [source.path];

      // Owner r-x: creating the exclusive target reservation must fail EACCES.
      await Process.run('/bin/chmod', ['500', locked.path]);
      try {
        final probe = File('${locked.path}/probe');
        var denied = true;
        try {
          probe.createSync();
          denied = false;
        } on FileSystemException {
          denied = true;
        }
        if (!denied) {
          if (probe.existsSync()) probe.deleteSync();
          markTestSkipped('chmod 0o500 does not deny writes for this user');
          return;
        }

        final result = await controller.renameLocalExportCore(
          source.path,
          'Target',
        );

        expect(result.newPath, isNull);
        expect(
          result.failure,
          '无法重命名，请稍后重试',
          reason: 'EACCES must not masquerade as an existing target',
        );
        expect(source.existsSync(), isTrue);
        expect(source.readAsStringSync(), 'source-bytes');
        expect(
          File('${locked.path}/1783917062_Target.wav').existsSync(),
          isFalse,
        );
        expect(controller.exportedPaths, [source.path]);
      } finally {
        await Process.run('/bin/chmod', ['700', locked.path]);
      }
    },
  );
}
