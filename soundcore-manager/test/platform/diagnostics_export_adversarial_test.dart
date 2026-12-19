// Adversarial diagnostics-bundle coverage:
//   * redaction of mixed-case/no-space headers, multiple secrets per line,
//     full-width colons, boundary token lengths, hyphenated Bluetooth
//     addresses, idempotence, home directories containing spaces and empty
//     home directories;
//   * atomic export over a pre-existing target and stale tmp file, repeated
//     same-second directory exports, zero-padded timestamps, malformed UTF-8
//     logs, partial-line trimming at the byte window, Startup lines outside
//     the bounded tail, multiple Startup lines, secrets inside the audio-input
//     snapshot and lazy snapshot invocation.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Built from adjacent literals so the source tree never contains a literal
// user-home path.
const String _home = '/Us' 'ers/alice';
const String _homeWithSpace = '/Us' 'ers/al ice';
const String _otherHome = '/Us' 'ers/bob';

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('anker_diag_adv_');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  return dir;
}

List<String> _sectionBodies(String content) {
  final headings = RegExp(r'^## .*$', multiLine: true).allMatches(content).toList();
  return [
    for (var i = 0; i < headings.length; i++)
      content.substring(
        headings[i].end,
        i + 1 < headings.length ? headings[i + 1].start : content.length,
      ),
  ];
}

AudioInputStatus _audioStatus({String? defaultInputName}) => AudioInputStatus(
  supported: true,
  pluginInstalled: true,
  deviceId: 42,
  isDefault: false,
  defaultInputName: defaultInputName,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('redaction adversarial inputs', () {
    test('mixed casing, multiple secrets, full-width colon and boundary lengths', () {
      const input = '''
2026-12-15T08:09:11.000Z upstream HTTP 429 at 2026-12-15T08:09:11.000Z
authorization:Bearer tightly-bound-token
Authorization:    Bearer     spaced-token-xyz
api_key = "quoted-secret" token：fullwidth-token secret："quoted-cn"
Bearer abcdef
sk-abcdef
device aa-bb-cc-dd-ee-ff and AA:BB:CC:DD:EE:FF
WiFi-1730000000000 SSID=OfficeAP 密码：hunter2
中文行保留：这是正常日志
''';
      final result = redactDiagnosticsText(input, homeDirectory: _home);

      for (final secret in const [
        'tightly-bound-token',
        'spaced-token-xyz',
        'quoted-secret',
        'fullwidth-token',
        'quoted-cn',
        'abcdef',
        'aa-bb-cc-dd-ee-ff',
        'AA:BB:CC:DD:EE:FF',
        'WiFi-1730000000000',
        'OfficeAP',
        'hunter2',
      ]) {
        expect(result.text, isNot(contains(secret)), reason: secret);
      }
      expect(result.text, contains('Bearer <redacted>'));
      expect(result.text, contains('sk-<redacted>'));
      expect(result.text, contains('HTTP 429'));
      expect(result.text, contains('2026-12-15T08:09:11.000Z'));
      expect(result.text, contains('中文行保留：这是正常日志'));
      expect(result.replacements, greaterThan(0));
    });

    test('redaction is idempotent on already-redacted text', () {
      const input =
          'Authorization: Bearer abc123456 api_key=keyval123 sk-abcdef123 '
          'WiFi-1730000000000 SSID=OfficeAP 密码：hunter2 '
          'device 11:22:33:44:55:66 path $_home/Documents/x\n';
      final once = redactDiagnosticsText(input, homeDirectory: _home);
      expect(once.text, isNot(contains('abc123456')));
      expect(once.text, isNot(contains('keyval123')));
      final twice = redactDiagnosticsText(once.text, homeDirectory: _home);
      expect(twice.text, once.text);
    });

    test('home directory containing spaces is replaced literally before regex fallback', () {
      const input =
          'log line $_homeWithSpace/Documents/rec.opus and $_otherHome/tmp\n';
      final result = redactDiagnosticsText(
        input,
        homeDirectory: _homeWithSpace,
      );
      expect(result.text, contains('~/Documents/rec.opus'));
      expect(result.text, contains('~/tmp'));
      expect(result.text, isNot(contains(_homeWithSpace)));
      expect(result.text, isNot(contains(_otherHome)));
    });

    test('empty home directory still redacts header variants and preserves normal text', () {
      const input =
          'normal words here\n'
          'authorization: Bearer abc123456\n'
          '$_otherHome/Documents/x\n';
      final result = redactDiagnosticsText(input, homeDirectory: '');
      expect(result.text, contains('normal words here'));
      expect(result.text, isNot(contains('~n')));
      expect(result.text, isNot(contains('abc123456')));
      expect(result.text, contains('~/Documents/x'));
    });

    test('redacts an SSID whose value contains spaces', () {
      const input = 'SSID=My Home WiFi\n';
      final result = redactDiagnosticsText(input, homeDirectory: '');
      expect(result.text, isNot(contains('My Home')));
      expect(result.text, isNot(contains('Home WiFi')));
      expect(result.text, contains('SSID=<redacted>'));
    });

    test('redacts a password whose value contains spaces', () {
      const input = 'password=open sesame\npassword="two words"\n';
      final result = redactDiagnosticsText(input, homeDirectory: '');
      expect(result.text, isNot(contains('sesame')));
      expect(result.text, isNot(contains('two words')));
      expect(result.text, contains('password=<redacted>'));
    });

    test('redacts a Chinese-labelled password whose value contains spaces', () {
      const input = '密码：open sesame\n';
      final result = redactDiagnosticsText(input, homeDirectory: '');
      expect(result.text, isNot(contains('sesame')));
      expect(result.text, contains('密码=<redacted>'));
    });

    test('redacts Bluetooth addresses adjacent to ASCII word characters', () {
      const input = 'dev_AA:BB:CC:DD:EE:FF and 11-22-33-44-55-66_id\n';
      final result = redactDiagnosticsText(input, homeDirectory: '');
      expect(result.text, isNot(contains('AA:BB:CC:DD:EE:FF')));
      expect(result.text, isNot(contains('11-22-33-44-55-66')));
      expect(result.text, contains('<bt-address>'));
    });

    test('redacts Bluetooth addresses touching letters, digits and separators', () {
      const input =
          'idAA:BB:CC:DD:EE:FF mac11:22:33:44:55:66 '
          'AA:BB:CC:DD:EE:FF0 MAC:AA:BB:CC:DD:EE:FF '
          'addr:11-22-33-44-55-66\n';
      final result = redactDiagnosticsText(input, homeDirectory: '');
      for (final secret in const [
        'AA:BB:CC:DD:EE:FF',
        '11:22:33:44:55:66',
        '11-22-33-44-55-66',
      ]) {
        expect(result.text, isNot(contains(secret)), reason: secret);
      }
      expect(result.text, contains('id<bt-address>'));
      expect(result.text, contains('mac<bt-address>'));
      expect(result.text, contains('<bt-address>0'));
      expect(result.text, contains('MAC:<bt-address>'));
      expect(result.text, contains('addr:<bt-address>'));
    });
  });

  group('export adversarial filesystem and content edges', () {
    test('export overwrites an existing target and stale tmp file atomically', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final destination = p.join(dir.path, 'diag.txt');
      File(destination).writeAsStringSync('stale old content');
      File('$destination.tmp').writeAsStringSync('stale tmp');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
        clock: () => DateTime(2026, 12, 15, 9, 8, 7),
      );

      final result = await exporter.exportBundle(destinationPath: destination);

      expect(result.path, destination);
      expect(File('$destination.tmp').existsSync(), isFalse);
      final content = File(destination).readAsStringSync();
      expect(content, contains('## 启动耗时'));
      expect(content, contains('[Startup] origin=cold-start'));
      expect(content, isNot(contains('stale old content')));
      expect(content, isNot(contains('stale tmp')));
    });

    test('same-second directory exports overwrite the same timestamped file cleanly', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final outDir = Directory(p.join(dir.path, 'reports'))..createSync();
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => _audioStatus(),
        homeDirectory: _home,
        clock: () => DateTime(2026, 12, 15, 9, 8, 7),
      );

      final first = await exporter.exportBundle(destinationPath: outDir.path);
      final second = await exporter.exportBundle(destinationPath: outDir.path);

      expect(first.path, second.path);
      expect(
        second.path,
        p.join(outDir.path, 'soundcore-diagnostics-20261215-090807.txt'),
      );
      expect(File('${second.path}.tmp').existsSync(), isFalse);
      expect(File(second.path).readAsStringSync(), contains('## ASR 日志'));
    });

    test('single-digit timestamp fields are zero padded', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final outDir = Directory(p.join(dir.path, 'out'))..createSync();
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
        clock: () => DateTime(2026, 1, 2, 3, 4, 5),
      );

      final result = await exporter.exportBundle(destinationPath: outDir.path);
      expect(
        result.path,
        p.join(outDir.path, 'soundcore-diagnostics-20260102-030405.txt'),
      );
    });

    test('audio input snapshot is resolved lazily once per export', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      var snapshotCalls = 0;
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async {
          snapshotCalls++;
          return _audioStatus();
        },
        homeDirectory: _home,
      );
      expect(snapshotCalls, 0);

      await exporter.exportBundle(
        destinationPath: p.join(dir.path, 'lazy.txt'),
      );
      expect(snapshotCalls, 1);
    });

    test('malformed UTF-8 log bytes still export and redact secrets', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsBytesSync(<int>[
          0x41,
          0xC3,
          0x28,
          0x0A,
          ...utf8.encode('bridge-line-ok api_key=hidden123\n'),
          ...utf8.encode('[Startup] origin=cold-start\n'),
        ], flush: true);
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsBytesSync(<int>[0x42, 0xFF, 0x0A], flush: true);
      final destination = p.join(dir.path, 'malformed.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
      );

      final result = await exporter.exportBundle(destinationPath: destination);
      expect(result.path, destination);
      final content = File(destination).readAsStringSync();
      expect(content, contains('bridge-line-ok'));
      expect(content, contains('[Startup] origin=cold-start'));
      expect(content, isNot(contains('hidden123')));
      expect(File('$destination.tmp').existsSync(), isFalse);
    });

    test('byte-window truncation drops a partial first line', () async {
      final dir = _tempDir();
      final lines = List<String>.generate(
        100,
        (i) => 'bridge-line-${(i + 1).toString().padLeft(4, '0')}-${'x' * 200}',
      );
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('${lines.join('\n')}\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final destination = p.join(dir.path, 'bounded.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
        maxLinesPerLog: 400,
        maxBytesPerLog: 800,
      );

      await exporter.exportBundle(destinationPath: destination);
      final bridgeSection = _sectionBodies(
        File(destination).readAsStringSync(),
      )[2];
      final sectionLines = bridgeSection
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      expect(sectionLines, isNotEmpty);
      expect(sectionLines.last, lines.last);
      expect(sectionLines.length, lessThan(10));
      for (final line in sectionLines) {
        expect(
          RegExp(r'^bridge-line-\d{4}-x{200}$').hasMatch(line),
          isTrue,
          reason: 'partial line leaked: $line',
        );
      }
      expect(sectionLines, isNot(contains(lines.first)));
    });

    test('Startup lines outside the bounded tail are reported absent', () async {
      final dir = _tempDir();
      final lines = List<String>.generate(
        1000,
        (i) => i == 0
            ? '[Startup] origin=old summaryAt=+1ms'
            : 'bridge-line-${(i + 1).toString().padLeft(4, '0')}',
      );
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('${lines.join('\n')}\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final destination = p.join(dir.path, 'startup-out-of-tail.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
        maxLinesPerLog: 50,
        maxBytesPerLog: 64 * 1024,
      );

      await exporter.exportBundle(destinationPath: destination);
      final startupSection = _sectionBodies(
        File(destination).readAsStringSync(),
      )[0];
      expect(startupSection, contains('(无 [Startup] 记录)'));
      expect(startupSection, isNot(contains('origin=old')));
    });

    test('multiple Startup lines inside the tail are kept in order', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync(
          '[Startup] origin=cold-start summaryAt=+1ms\n'
          '[Bridge] connected to 127.0.0.1:17890\n'
          '[Startup] origin=warm summaryAt=+2ms\n',
        );
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final destination = p.join(dir.path, 'startup-multiple.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
      );

      await exporter.exportBundle(destinationPath: destination);
      final startupSection = _sectionBodies(
        File(destination).readAsStringSync(),
      )[0];
      final coldIndex = startupSection.indexOf('origin=cold-start');
      final warmIndex = startupSection.indexOf('origin=warm');
      expect(coldIndex, isNonNegative);
      expect(warmIndex, greaterThan(coldIndex));
    });

    test(
      'exported bundle does not contain space-bearing or adjacent secrets',
      () async {
        final dir = _tempDir();
        final bridgeLog = File(p.join(dir.path, 'bridge.log'))
          ..writeAsStringSync(
            'SSID=My Home WiFi\n'
            'password="two words"\n'
            'dev_AA:BB:CC:DD:EE:FF\n',
          );
        final asrLog = File(p.join(dir.path, 'asr.log'))
          ..writeAsStringSync('[ASR] ready\n');
        final destination = p.join(dir.path, 'diag.txt');
        final exporter = DiagnosticsExporter(
          bridgeLogFile: bridgeLog,
          asrLogFile: asrLog,
          audioInputSnapshot: () async => const AudioInputStatus.unknown(),
          homeDirectory: '',
        );

        final result = await exporter.exportBundle(
          destinationPath: destination,
        );
        final content = File(result.path).readAsStringSync();
        expect(content, isNot(contains('Home WiFi')));
        expect(content, isNot(contains('two words')));
        expect(content, isNot(contains('AA:BB:CC:DD:EE:FF')));
      },
    );

    test('secrets and home paths in the audio input snapshot are redacted', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final destination = p.join(dir.path, 'snapshot-secret.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => _audioStatus(
          defaultInputName:
              '$_home/Bearer snapshot-token123 sk-snap123456',
        ),
        homeDirectory: _home,
      );

      final result = await exporter.exportBundle(destinationPath: destination);
      final content = File(destination).readAsStringSync();
      expect(content, contains('supported'));
      expect(content, isNot(contains(_home)));
      expect(content, isNot(contains('snapshot-token123')));
      expect(content, isNot(contains('sk-snap123456')));
      expect(result.redactions, greaterThan(0));
    });
  });
}
