// Per-pattern isolation of diagnostics redaction plus an end-to-end bundle
// export that plants every secret class in logs and the audio snapshot.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Built from adjacent literals so the source tree never contains a literal
// user-home path.
const String _homeWithMeta = '/Us' 'ers/qa+one.[a] space';
const String _otherHome = '/Us' 'ers/other-2';

class _RedactionCase {
  const _RedactionCase(
    this.name, {
    required this.input,
    this.home = '',
    required this.expected,
    required this.replacements,
    required this.secrets,
    this.zeroOnSecondPass = false,
  });

  final String name;
  final String input;
  final String home;
  final String expected;
  final int replacements;
  final List<String> secrets;
  final bool zeroOnSecondPass;
}

final List<_RedactionCase> _cases = <_RedactionCase>[
  const _RedactionCase(
    'literal home with regex metacharacters before the fallback',
    input:
        'literal $_homeWithMeta/Documents/a.opus other $_otherHome/b.opus\n',
    home: _homeWithMeta,
    expected: 'literal ~/Documents/a.opus other ~/b.opus\n',
    replacements: 2,
    secrets: <String>[_homeWithMeta, _otherHome, 'qa+one', 'other-2'],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'Authorization Bearer header',
    input: 'Authorization: Bearer auth-token-123456\nnext\n',
    expected: 'Authorization: Bearer <redacted>\nnext\n',
    replacements: 1,
    secrets: <String>['auth-token-123456'],
  ),
  const _RedactionCase(
    'lowercase authorization bearer header normalizes to the placeholder',
    input: 'authorization: bearer lower-token-654321\n',
    expected: 'Authorization: Bearer <redacted>\n',
    replacements: 1,
    secrets: <String>['lower-token-654321'],
  ),
  const _RedactionCase(
    'standalone Bearer token',
    input: 'header Bearer standalone.tok~+/=-12 end\n',
    expected: 'header Bearer <redacted> end\n',
    replacements: 1,
    secrets: <String>['standalone.tok~+/=-12'],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'short Bearer token below the minimum length is left intact',
    input: 'short Bearer abc tail\n',
    expected: 'short Bearer abc tail\n',
    replacements: 0,
    secrets: <String>[],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'api_key label with equals',
    input: 'api_key: labelValue987\nkeep\n',
    expected: 'api_key=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['labelValue987'],
  ),
  const _RedactionCase(
    'api-key label with colon',
    input: 'api-key: labelValue987\nkeep\n',
    expected: 'api-key=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['labelValue987'],
  ),
  const _RedactionCase(
    'token label with equals',
    input: 'token: labelValue987\nkeep\n',
    expected: 'token=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['labelValue987'],
  ),
  const _RedactionCase(
    'secret label with equals',
    input: 'secret: labelValue987\nkeep\n',
    expected: 'secret=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['labelValue987'],
  ),
  const _RedactionCase(
    'passwd label with equals',
    input: 'passwd: labelValue987\nkeep\n',
    expected: 'passwd=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['labelValue987'],
  ),
  const _RedactionCase(
    'password label with equals',
    input: 'password: labelValue987\nkeep\n',
    expected: 'password=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['labelValue987'],
  ),
  const _RedactionCase(
    'token label with full-width colon',
    input: 'token：fullWidthValue987\nkeep\n',
    expected: 'token=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['fullWidthValue987'],
  ),
  const _RedactionCase(
    'double-quoted value containing spaces',
    input: 'password="correct horse battery"\nkeep\n',
    expected: 'password=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['correct horse battery', 'horse'],
  ),
  const _RedactionCase(
    'single-quoted value containing spaces',
    input: "api_key='single quoted value'\nkeep\n",
    expected: 'api_key=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['single quoted value'],
  ),
  const _RedactionCase(
    'unquoted value containing spaces',
    input: 'secret=two words value\nkeep\n',
    expected: 'secret=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['two words value'],
  ),
  const _RedactionCase(
    'multiple labels on one line stop at the next label',
    input: 'token: tokA api_key=keyB password: "pass C"\nkeep\n',
    expected: 'token=<redacted> api_key=<redacted> password=<redacted>\nkeep\n',
    replacements: 3,
    secrets: <String>['tokA', 'keyB', 'pass C'],
  ),
  const _RedactionCase(
    'Bearer nested inside a labelled token value',
    input: 'token: Bearer nested-token-456\nkeep\n',
    expected: 'token=<redacted>\nkeep\n',
    replacements: 2,
    secrets: <String>['nested-token-456'],
  ),
  const _RedactionCase(
    'sk- provider secret prefix',
    input: 'key sk-proj-AbCdEf123 tail\nkeep\n',
    expected: 'key sk-<redacted> tail\nkeep\n',
    replacements: 1,
    secrets: <String>['sk-proj-AbCdEf123', 'AbCdEf123'],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'WiFi numeric network name',
    input: 'net WiFi-1730000000123 tail\nkeep\n',
    expected: 'net <wifi-ssid> tail\nkeep\n',
    replacements: 1,
    secrets: <String>['WiFi-1730000000123'],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'lowercase wifi numeric network name',
    input: 'net wifi-123456 tail\n',
    expected: 'net <wifi-ssid> tail\n',
    replacements: 1,
    secrets: <String>['wifi-123456'],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'SSID value containing spaces',
    input: 'SSID=Office WiFi 5G\nkeep\n',
    expected: 'SSID=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['Office WiFi 5G'],
  ),
  const _RedactionCase(
    'SSID value stops before a following label on the same line',
    input: 'SSID=Home Net api_key=keyC\nkeep\n',
    expected: 'SSID=<redacted> api_key=<redacted>\nkeep\n',
    replacements: 2,
    secrets: <String>['Home Net', 'keyC'],
  ),
  const _RedactionCase(
    'Chinese password label',
    input: '密码：my secret pass\nkeep\n',
    expected: '密码=<redacted>\nkeep\n',
    replacements: 1,
    secrets: <String>['my secret pass'],
  ),
  const _RedactionCase(
    'Bluetooth colon address',
    input: 'device AA:BB:CC:DD:EE:FF end\nkeep\n',
    expected: 'device <bt-address> end\nkeep\n',
    replacements: 1,
    secrets: <String>['AA:BB:CC:DD:EE:FF'],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'Bluetooth hyphen address',
    input: 'device 11-22-33-44-55-66 end\nkeep\n',
    expected: 'device <bt-address> end\nkeep\n',
    replacements: 1,
    secrets: <String>['11-22-33-44-55-66'],
    zeroOnSecondPass: true,
  ),
  const _RedactionCase(
    'Bluetooth addresses adjacent to alphanumeric suffixes',
    input: 'mac=AA:BB:CC:DD:EE:FFx id=11-22-33-44-55-66y\nkeep\n',
    expected: 'mac=<bt-address>x id=<bt-address>y\nkeep\n',
    replacements: 2,
    secrets: <String>['AA:BB:CC:DD:EE:FF', '11-22-33-44-55-66'],
    zeroOnSecondPass: true,
  ),
];

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('anker_diag_hardening_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  return dir;
}

List<String> _sectionBodies(String content) {
  final headings = RegExp(
    r'^## .*$',
    multiLine: true,
  ).allMatches(content).toList();
  return <String>[
    for (var i = 0; i < headings.length; i++)
      content.substring(
        headings[i].end,
        i + 1 < headings.length ? headings[i + 1].start : content.length,
      ),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('redactDiagnosticsText isolated patterns', () {
    for (final c in _cases) {
      test(c.name, () {
        final first = redactDiagnosticsText(c.input, homeDirectory: c.home);
        expect(first.text, c.expected);
        expect(first.replacements, c.replacements);
        for (final secret in c.secrets) {
          expect(
            first.text,
            isNot(contains(secret)),
            reason: 'leaked "$secret"',
          );
        }
        final second = redactDiagnosticsText(first.text, homeDirectory: c.home);
        expect(second.text, first.text, reason: 'redaction must be idempotent');
        if (c.zeroOnSecondPass) {
          expect(second.replacements, 0);
        }
      });
    }
  });

  test('exportBundle keeps every secret class out of the written bundle', () async {
    final dir = _tempDir();
    final bridgeLog = File(p.join(dir.path, 'soundcore-bridge.log'))
      ..writeAsStringSync('''
2026-12-15T08:00:00.000Z [Startup] origin=cold-start
2026-12-15T08:00:01.000Z [Startup] home=$_homeWithMeta/Library/Logs/soundcore-bridge.log
2026-12-15T08:00:02.000Z [Bridge] Authorization: Bearer bridge-token-123456
2026-12-15T08:00:03.000Z [Bridge] standalone Bearer bridge-standalone-789
2026-12-15T08:00:04.000Z [Bridge] sk-bridge-abcdef123456
2026-12-15T08:00:05.000Z [Bridge] api_key=bridge-api-key-111
2026-12-15T08:00:06.000Z [Bridge] token: bridge-token-222
2026-12-15T08:00:07.000Z [Bridge] secret=bridge-secret-333
2026-12-15T08:00:08.000Z [Bridge] passwd=bridge-passwd-444
2026-12-15T08:00:09.000Z [Bridge] password="bridge pass 555"
2026-12-15T08:00:10.000Z [Bridge] WiFi-1730000000000
2026-12-15T08:00:11.000Z [Bridge] SSID=Office WiFi 5G
2026-12-15T08:00:12.000Z [Bridge] 密码：bridge pass 666
2026-12-15T08:00:13.000Z [Bridge] device AA:BB:CC:DD:EE:FF and 11-22-33-44-55-66
''');
    final asrLog = File(p.join(dir.path, 'soundcore-asr.log'))
      ..writeAsStringSync('''
2026-12-15T08:01:00.000Z [ASR] probe ok api_key=asr-api-key-111
2026-12-15T08:01:01.000Z [ASR] token：asr-token-222
2026-12-15T08:01:02.000Z [ASR] Authorization: Bearer asr-bridge-token-999
2026-12-15T08:01:03.000Z [ASR] path $_otherHome/Documents/x.opus
''');
    final destination = p.join(dir.path, 'out', 'diag.txt');
    final exporter = DiagnosticsExporter(
      bridgeLogFile: bridgeLog,
      asrLogFile: asrLog,
      audioInputSnapshot: () async => AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: true,
        defaultInputName:
            'SSID=Audio WiFi 7G password=audio pass 888 $_homeWithMeta/Audio',
      ),
      homeDirectory: _homeWithMeta,
      maxLinesPerLog: 100,
      maxBytesPerLog: 64 * 1024,
      clock: () => DateTime(2026, 12, 15, 9, 8, 7),
    );

    final result = await exporter.exportBundle(destinationPath: destination);

    expect(result.path, destination);
    expect(result.sections, <String>['startup', 'audioInput', 'bridgeLog', 'asrLog']);
    expect(result.redactions, greaterThan(0));
    final target = File(destination);
    expect(target.existsSync(), isTrue);
    expect(File('$destination.tmp').existsSync(), isFalse);
    expect(
      dir
          .listSync(recursive: true)
          .where((e) => e.path.endsWith('.tmp')),
      isEmpty,
    );

    final content = target.readAsStringSync();
    expect(result.bytes, utf8.encode(content).length);
    final headings = content
        .split('\n')
        .where((line) => line.startsWith('## '))
        .toList();
    expect(headings, <String>['## 启动耗时', '## 音频输入', '## 桥接日志', '## ASR 日志']);
    final bodies = _sectionBodies(content);
    expect(bodies, hasLength(4));
    expect(bodies[0], contains('[Startup] origin=cold-start'));
    expect(bodies[0], contains('~/Library/Logs/soundcore-bridge.log'));
    expect(bodies[1], contains('SSID=<redacted>'));
    expect(bodies[1], contains('password=<redacted>'));
    expect(bodies[2], contains('<wifi-ssid>'));
    expect(bodies[3], contains('api_key=<redacted>'));

    for (final placeholder in const <String>[
      'Bearer <redacted>',
      'sk-<redacted>',
      'api_key=<redacted>',
      'token=<redacted>',
      'secret=<redacted>',
      'passwd=<redacted>',
      'password=<redacted>',
      '<wifi-ssid>',
      'SSID=<redacted>',
      '密码=<redacted>',
      '<bt-address>',
      '~/Documents/x.opus',
    ]) {
      expect(content, contains(placeholder));
    }

    for (final secret in <String>[
      'bridge-token-123456',
      'bridge-standalone-789',
      'sk-bridge-abcdef123456',
      'bridge-api-key-111',
      'bridge-token-222',
      'bridge-secret-333',
      'bridge-passwd-444',
      'bridge pass 555',
      'WiFi-1730000000000',
      'Office WiFi 5G',
      'bridge pass 666',
      'AA:BB:CC:DD:EE:FF',
      '11-22-33-44-55-66',
      'asr-api-key-111',
      'asr-token-222',
      'asr-bridge-token-999',
      _homeWithMeta,
      _otherHome,
      'Audio WiFi 7G',
      'audio pass 888',
    ]) {
      expect(content, isNot(contains(secret)), reason: 'leaked "$secret"');
    }
  });
}
