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

  test('a window without a newline expands backwards to find a boundary', () async {
    await log.writeAsString('HEAD\n${'x' * 50}\n${'y' * 20}');
    final tail = await readBridgeLogTail(log, lines: 50, maxBytes: 16);
    expect(tail, 'y' * 20);
    expect(tail, isNotEmpty);
    expect(tail, isNot(contains('x')));
  });

  test('a window without a newline at the scan cap returns its text', () async {
    await log.writeAsString('x' * 1000);
    final tail = await readBridgeLogTail(log, lines: 50, maxBytes: 16);
    expect(tail, isNotEmpty);
    expect(tail, 'x' * 64, reason: 'the scan is capped at four times maxBytes');
  });

  test('a single line shorter than maxBytes is returned whole', () async {
    await log.writeAsString('single line without newline');
    expect(
      await readBridgeLogTail(log, maxBytes: 64),
      'single line without newline',
    );
  });

  test('the default 64 KB tail window is non-empty for one long line', () async {
    final content = 'z' * (64 * 1024 + 100);
    await log.writeAsString(content);
    final tail = await readBridgeLogTail(log);
    expect(tail, isNotEmpty);
    expect(tail, content);
  });

  test('non-positive lines or maxBytes return an empty tail', () async {
    await log.writeAsString('line 1\nline 2\n');
    expect(await readBridgeLogTail(log, lines: 0), isEmpty);
    expect(await readBridgeLogTail(log, lines: -1), isEmpty);
    expect(await readBridgeLogTail(log, maxBytes: 0), isEmpty);
    expect(await readBridgeLogTail(log, maxBytes: -10), isEmpty);
  });
}
