// B11: the raw exception must stay somewhere a bug report can reach it, even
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
    () {
      final file = File('${dir.path}/nested/Library/Logs/soundcore-bridge.log');

      appendAppLog(
        file,
        '[App] BLE connect: PlatformException(code: gatt-133)',
      );
      appendAppLog(file, '[App] Wi-Fi export: TimeoutException after 45s');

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
    () {
      final file = File('${dir.path}/soundcore-bridge.log')
        ..writeAsStringSync('x' * (1024 * 1024));

      appendAppLog(file, '[App] at the boundary');

      final text = file.readAsStringSync();
      expect(text, startsWith('x' * 16), reason: 'exactly 1 MB is not rotated');
      expect(text, endsWith('[App] at the boundary\n'));
    },
  );

  test('appendAppLog rotates a file over 1 MB instead of growing forever', () {
    final file = File('${dir.path}/soundcore-bridge.log')
      ..writeAsStringSync('old-line\n${'x' * (1024 * 1024)}');

    appendAppLog(file, '[App] after rotation');

    final text = file.readAsStringSync();
    expect(text, isNot(contains('old-line')));
    expect(text, isNot(contains('xxxx')));
    expect(text, endsWith('[App] after rotation\n'));
    expect(file.lengthSync(), lessThan(1024));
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
