// The raw exception must stay somewhere a bug report can reach it, even
// when the user only sees 「一句原因 + 一个动作」. `logAppError` prints in debug
// and appends to the shared log in release; `appendAppLog` owns the file shape
// and rotation so that part is testable without entering release mode.

import 'dart:io';

import 'package:anker_recorder/platform/app_log.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('anker_app_log_');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test(
    'appendAppLog creates parent dirs and appends timestamped [App] lines',
    () async {
      final file = File('${dir.path}/nested/Library/Logs/soundcore-bridge.log');

      await appendAppLog(
        file,
        '[App] BLE connect: PlatformException(code: gatt-133)',
      );
      await appendAppLog(file, '[App] Wi-Fi export: TimeoutException after 45s');

      final lines = file.readAsLinesSync();
      expect(lines, hasLength(2));
      expect(lines[0], matches(RegExp(r'^\d{4}-\d{2}-\d{2}T')));
      expect(lines[0], contains('[App] BLE connect:'));
      expect(lines[0], contains('PlatformException(code: gatt-133)'));
      expect(lines[1], contains('[App] Wi-Fi export:'));
    },
  );

  test(
    'appendAppLog keeps appending while the file is at the 1 MB boundary',
    () async {
      final file = File('${dir.path}/soundcore-bridge.log')
        ..writeAsStringSync('x' * (1024 * 1024));

      await appendAppLog(file, '[App] at the boundary');

      final text = file.readAsStringSync();
      expect(text, startsWith('x' * 16), reason: 'exactly 1 MB is not rotated');
      expect(text, endsWith('[App] at the boundary\n'));
      expect(
        File('${file.path}.1').existsSync(),
        isFalse,
        reason: 'the rotation threshold is strictly greater than 1 MB',
      );
    },
  );

  test(
    'appendAppLog rotates a file over 1 MB to .log.1 and keeps its bytes',
    () async {
      final oldContent = 'old-line\n${'x' * (1024 * 1024)}';
      final file = File('${dir.path}/soundcore-bridge.log')
        ..writeAsStringSync(oldContent);

      await appendAppLog(file, '[App] after rotation');

      final text = file.readAsStringSync();
      expect(text, isNot(contains('old-line')));
      expect(text, isNot(contains('xxxx')));
      expect(text, endsWith('[App] after rotation\n'));
      expect(file.lengthSync(), lessThan(1024));
      // The rotation keeps the session that led up to the problem instead of
      // truncating it away.
      expect(File('${file.path}.1').readAsStringSync(), oldContent);
    },
  );

  test('rotation replaces the previous .log.1 instead of appending to it',
      () async {
    final oldContent = 'current\n${'x' * (1024 * 1024)}';
    final file = File('${dir.path}/soundcore-bridge.log')
      ..writeAsStringSync(oldContent);
    File('${file.path}.1').writeAsStringSync('stale');

    await appendAppLog(file, '[App] newest');

    expect(File('${file.path}.1').readAsStringSync(), oldContent);
    expect(file.readAsStringSync(), endsWith('[App] newest\n'));
  });

  test('a burst of appends is written in order and loses no line', () async {
    final file = File('${dir.path}/soundcore-bridge.log');
    final pending = <Future<void>>[
      for (var i = 0; i < 40; i++) appendAppLog(file, '[App] line $i'),
    ];
    await Future.wait(pending);

    final lines = file.readAsLinesSync();
    expect(lines, hasLength(40));
    for (var i = 0; i < lines.length; i++) {
      expect(
        lines[i],
        endsWith('[App] line $i'),
        reason: 'line $i out of order',
      );
    }
  });

  test('logAppError keeps the raw PlatformException details for the log', () {
    // In the test VM `kReleaseMode` is false, so this only exercises the
    // debugPrint path; the release file write is covered by appendAppLog above.
    expect(
      () => logAppError(
        'BLE connect',
        PlatformException(
          code: 'gatt-133',
          message: 'write failed',
          details: 'Error Domain=CBATTErrorDomain Code=3',
        ),
      ),
      returnsNormally,
    );
  });
}
