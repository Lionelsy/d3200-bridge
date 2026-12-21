import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('anker_diag_locale_test_');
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
  return [
    for (var i = 0; i < headings.length; i++)
      content.substring(
        headings[i].end,
        i + 1 < headings.length ? headings[i + 1].start : content.length,
      ),
  ];
}

AudioInputStatus _audioStatus() => const AudioInputStatus(
  supported: true,
  pluginInstalled: true,
  deviceId: 42,
  isDefault: true,
  defaultInputName: 'soundcore Work',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('password redaction output follows the active locale', () {
    const input = '密码：hunter2\npassword=passval000\n';

    final zhResult = redactDiagnosticsText(input, homeDirectory: '');
    expect(zhResult.text, contains('密码=<redacted>'));
    expect(zhResult.text, isNot(contains('hunter2')));

    AppL10n.apply(const Locale('en'));
    final enResult = redactDiagnosticsText(input, homeDirectory: '');
    expect(enResult.text, contains('password=<redacted>'));
    expect(enResult.text, isNot(contains('hunter2')));
    expect(enResult.text, isNot(contains('密码')));
  });

  test('English bundle localizes headers, sections and placeholders', () async {
    final dir = _tempDir();
    final bridgeLog = File(p.join(dir.path, 'bridge.log'))
      ..writeAsStringSync('''
2026-12-15T08:00:00.000Z [Startup] origin=cold-start
2026-12-15T08:00:01.000Z [Bridge] connected to 127.0.0.1:17890
密码：hunter2
''');
    final missingAsr = File(p.join(dir.path, 'missing-asr.log'));
    final destination = p.join(dir.path, 'diag.txt');
    final exporter = DiagnosticsExporter(
      bridgeLogFile: bridgeLog,
      asrLogFile: missingAsr,
      audioInputSnapshot: () async => throw StateError('no snapshot'),
      homeDirectory: '',
      maxLinesPerLog: 100,
      maxBytesPerLog: 64 * 1024,
      clock: () => DateTime(2026, 12, 15, 9, 8, 7),
    );

    AppL10n.apply(const Locale('en'));
    final result = await exporter.exportBundle(destinationPath: destination);
    final content = File(destination).readAsStringSync();

    expect(result.sections, ['startup', 'audioInput', 'bridgeLog', 'asrLog']);
    expect(content, contains('# Diagnostics'));
    expect(content, contains('- Generated at: 2026-12-15T09:08:07.000'));
    expect(content, contains('- System: '));
    expect(content, contains('- Log limit: 100 lines / 65536 bytes each'));
    expect(
      content.split('\n').where((line) => line.startsWith('## ')).toList(),
      [
        '## Startup timing',
        '## Audio input',
        '## Bridge log',
        '## ASR log',
      ],
    );

    final bodies = _sectionBodies(content);
    expect(bodies, hasLength(4));
    expect(bodies[0], contains('[Startup] origin=cold-start'));
    expect(bodies[1], contains('(audio input snapshot unavailable)'));
    expect(bodies[2], contains('[Bridge] connected to 127.0.0.1:17890'));
    expect(bodies[2], contains('password=<redacted>'));
    expect(bodies[2], isNot(contains('hunter2')));
    expect(bodies[2], isNot(contains('密码')));
    expect(bodies[3], contains('(file not found)'));
  });

  test('English missing and empty log placeholders', () async {
    final dir = _tempDir();
    final missingBridge = File(p.join(dir.path, 'missing-bridge.log'));
    final emptyAsr = File(p.join(dir.path, 'empty-asr.log'))
      ..writeAsStringSync('');
    final destination = p.join(dir.path, 'diag.txt');
    final exporter = DiagnosticsExporter(
      bridgeLogFile: missingBridge,
      asrLogFile: emptyAsr,
      audioInputSnapshot: () async => _audioStatus(),
      homeDirectory: '',
      maxLinesPerLog: 100,
      maxBytesPerLog: 64 * 1024,
      clock: () => DateTime(2026, 12, 15, 9, 8, 7),
    );

    AppL10n.apply(const Locale('en'));
    await exporter.exportBundle(destinationPath: destination);
    final bodies = _sectionBodies(File(destination).readAsStringSync());
    expect(bodies, hasLength(4));
    expect(bodies[0], contains('(file not found)'));
    expect(bodies[1], contains('supported'));
    expect(bodies[3], contains('(empty)'));
  });

  test('English startup section without Startup lines', () async {
    final dir = _tempDir();
    final bridgeLog = File(p.join(dir.path, 'bridge.log'))
      ..writeAsStringSync('2026-12-15T08:00:01.000Z [Bridge] connected to\n');
    final asrLog = File(p.join(dir.path, 'asr.log'))
      ..writeAsStringSync('[ASR] ready\n');
    final destination = p.join(dir.path, 'diag.txt');
    final exporter = DiagnosticsExporter(
      bridgeLogFile: bridgeLog,
      asrLogFile: asrLog,
      audioInputSnapshot: () async => _audioStatus(),
      homeDirectory: '',
      maxLinesPerLog: 100,
      maxBytesPerLog: 64 * 1024,
      clock: () => DateTime(2026, 12, 15, 9, 8, 7),
    );

    AppL10n.apply(const Locale('en'));
    await exporter.exportBundle(destinationPath: destination);
    final bodies = _sectionBodies(File(destination).readAsStringSync());
    expect(bodies[0], contains('(no [Startup] entries)'));
  });
}
