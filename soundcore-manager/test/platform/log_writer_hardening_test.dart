// Hardening coverage for the shared LogFileWriter used by BridgeService and
// appendAppLog: singleton identity per path, cross-source ordering, one
// rotation across a concurrent burst, failed rotation fallback, and recovery
// after a failed parent creation.

import 'dart:io';

import 'package:anker_recorder/platform/app_log.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('anker_log_writer_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  return dir;
}

final RegExp _timestampPrefix = RegExp(
  r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('writer identity is per absolute path and interleaved sources keep call order', () async {
    final dir = _tempDir();
    final file = File(p.join(dir.path, 'nested', 'soundcore-bridge.log'));

    final first = logFileWriterFor(file);
    final second = logFileWriterFor(File(file.absolute.path));
    expect(identical(first, second), isTrue);

    final service = BridgeService.forTesting(logFile: file);
    service.logStartup('[Startup] first');
    final a1 = appendAppLog(file, '[App] second');
    service.logStartup('[Startup] third');
    final a2 = appendAppLog(file, '[App] fourth');

    await service.flushLog();
    await Future.wait(<Future<void>>[a1, a2]);

    expect(file.existsSync(), isTrue);
    expect(p.isWithin(dir.path, file.path), isTrue);
    final raw = file.readAsStringSync();
    expect(raw.endsWith('\n'), isTrue);
    final lines = raw.split('\n');
    expect(lines.last, isEmpty);
    final nonEmpty = lines.sublist(0, lines.length - 1);
    expect(nonEmpty, hasLength(4));
    for (final line in nonEmpty) {
      expect(line, matches(_timestampPrefix));
    }
    expect(nonEmpty[0], endsWith('[Startup] first'));
    expect(nonEmpty[1], endsWith('[App] second'));
    expect(nonEmpty[2], endsWith('[Startup] third'));
    expect(nonEmpty[3], endsWith('[App] fourth'));
  });

  test('a concurrent 100-line burst over the threshold rotates once and keeps every line', () async {
    final dir = _tempDir();
    final file = File(p.join(dir.path, 'soundcore-bridge.log'));
    final oldContent = 'old-session\n${'x' * (1024 * 1024)}';
    final oldBytes = <int>[
      ...'old-session\n'.codeUnits,
      ...List<int>.filled(1024 * 1024, 0x78),
    ];
    file.writeAsBytesSync(oldBytes);
    expect(file.lengthSync(), greaterThan(LogFileWriter.defaultMaxBytes));

    final pending = <Future<void>>[
      for (var i = 0; i < 100; i++) appendAppLog(file, '[App] burst $i'),
    ];
    await Future.wait(pending);

    final rotated = File('${file.path}.1');
    expect(rotated.existsSync(), isTrue);
    expect(rotated.readAsBytesSync(), oldBytes);
    expect(File('${file.path}.2').existsSync(), isFalse);

    final lines = file.readAsLinesSync();
    expect(lines, hasLength(100));
    for (var i = 0; i < 100; i++) {
      expect(lines[i], matches(_timestampPrefix));
      expect(lines[i], endsWith('[App] burst $i'));
    }
    expect(file.readAsStringSync(), isNot(contains(oldContent.split('\n').first)));
  });

  test('failed rotation into a directory keeps appending to the current file', () async {
    final dir = _tempDir();
    final file = File(p.join(dir.path, 'soundcore-bridge.log'));
    final oldContent = 'old\n${'y' * (1024 * 1024 + 16)}';
    file.writeAsStringSync(oldContent);

    final rotatedDir = Directory('${file.path}.1');
    rotatedDir.createSync();
    final sentinel = File(p.join(rotatedDir.path, 'keep.txt'))
      ..writeAsStringSync('directory contents');

    await appendAppLog(file, '[App] after failed rotation');

    expect(rotatedDir.existsSync(), isTrue);
    expect(sentinel.existsSync(), isTrue);
    expect(sentinel.readAsStringSync(), 'directory contents');
    expect(File('${file.path}.2').existsSync(), isFalse);
    final content = file.readAsStringSync();
    expect(content.startsWith(oldContent), isTrue);
    expect(content, endsWith('[App] after failed rotation\n'));
    final lines = file.readAsLinesSync();
    expect(lines.last, endsWith('[App] after failed rotation'));
  });

  test('a failed parent write does not throw and the next append recovers', () async {
    final dir = _tempDir();
    final blocker = File(p.join(dir.path, 'blocker'))
      ..writeAsStringSync('not a directory');
    final file = File(p.join(blocker.path, 'logs', 'soundcore-bridge.log'));

    await appendAppLog(file, '[App] dropped while blocked');
    expect(file.existsSync(), isFalse);

    blocker.deleteSync();
    await appendAppLog(file, '[App] recovered after unblock');

    expect(file.existsSync(), isTrue);
    final lines = file.readAsLinesSync();
    expect(lines, hasLength(1));
    expect(lines.single, matches(_timestampPrefix));
    expect(lines.single, endsWith('[App] recovered after unblock'));
  });
}
