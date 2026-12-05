import 'dart:io';

import 'package:anker_recorder/platform/bridge_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late File log;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bridge-log-test');
    log = File('${dir.path}/soundcore-bridge.log');
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('returns the last N lines and ignores a trailing newline', () async {
    await log.writeAsString(
      '${[for (var i = 1; i <= 60; i++) 'line $i'].join('\n')}\n',
    );
    final tail = await readBridgeLogTail(log, lines: 50);
    final lines = tail.split('\n');
    expect(lines, hasLength(50));
    expect(lines.first, 'line 11');
    expect(lines.last, 'line 60');
  });

  test('missing and empty files return an empty tail', () async {
    expect(await readBridgeLogTail(log), isEmpty);
    await log.writeAsString('');
    expect(await readBridgeLogTail(log), isEmpty);
  });

  test('a bounded read drops the partial first line', () async {
    await log.writeAsString(
      'first line that will be cut\nsecond\nthird\nfourth\n',
    );
    final tail = await readBridgeLogTail(log, lines: 50, maxBytes: 30);
    expect(tail, isNot(contains('first line')));
    expect(tail, contains('fourth'));
    for (final line in tail.split('\n')) {
      expect(const ['second', 'third', 'fourth'], contains(line));
    }
  });
}
