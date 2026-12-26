// Sanitized diagnostics bundle: redaction rules, section layout, bounded log
// tails, missing/empty logs, atomic writes and isolation from production
// services, Keychain, settings and Wi-Fi sources.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Built from adjacent literals so the source tree never contains a literal
// user-home path.
const String _home = '/Us' 'ers/alice';
const String _homePrefix = '/Us' 'ers/';
const String _otherHome = '/Us' 'ers/bob';

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('anker_diag_test_');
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

  group('redactDiagnosticsText', () {
    test('removes credentials, SSID, Wi-Fi password, Bluetooth address and home', () {
      const input = '''
2026-12-15T08:09:10.123Z [Bridge] connected to 127.0.0.1:17890 HTTP 429
Authorization: Bearer abc123token
standalone Bearer standalone-token-xyz
sk-test-123456
api_key=keyval123
token: tokval456
secret=secval789
password: passval000
密码：hunter2
WiFi-1730000000000
SSID=OfficeAP
device AA:BB:CC:DD:EE:FF
device 11-22-33-44-55-66
$_home/Documents/rec.opus
$_otherHome/Documents/other.opus
2026-12-15T08:09:11.000Z [ASR] probe ok
''';
      final result = redactDiagnosticsText(input, homeDirectory: _home);

      expect(result.replacements, greaterThan(0));
      for (final secret in const [
        'abc123token',
        'standalone-token-xyz',
        'sk-test-123456',
        'keyval123',
        'tokval456',
        'secval789',
        'passval000',
        'hunter2',
        'WiFi-1730000000000',
        'OfficeAP',
        'AA:BB:CC:DD:EE:FF',
        '11-22-33-44-55-66',
        _home,
        _otherHome,
      ]) {
        expect(result.text, isNot(contains(secret)));
      }
      expect(result.text, contains('Bearer <redacted>'));
      expect(result.text, contains('sk-<redacted>'));
      expect(result.text, contains('api_key=<redacted>'));
      expect(result.text, contains('token=<redacted>'));
      expect(result.text, contains('secret=<redacted>'));
      expect(result.text, contains('password=<redacted>'));
      expect(result.text, contains('密码=<redacted>'));
      expect(result.text, contains('<wifi-ssid>'));
      expect(result.text, contains('SSID=<redacted>'));
      expect(result.text, contains('<bt-address>'));
      expect(result.text, contains('~/Documents/rec.opus'));
      expect(result.text, contains('~/Documents/other.opus'));
      expect(result.text, contains('HTTP 429'));
      expect(result.text, contains('2026-12-15T08:09:10.123Z'));
      expect(result.text, contains('[Bridge] connected to 127.0.0.1:17890'));
      expect(result.text, contains('[ASR] probe ok'));
    });

    test('empty home directory does not mangle text and still redacts secrets', () {
      const input = '''
normal line with words
api_key=abc123
path $_otherHome/file.txt
''';
      final result = redactDiagnosticsText(input, homeDirectory: '');

      expect(result.text, contains('normal line with words'));
      expect(result.text, isNot(contains('~n')));
      expect(result.text, isNot(contains('~h')));
      expect(result.text, isNot(contains('abc123')));
      expect(result.text, contains('api_key=<redacted>'));
      expect(result.text, contains('~/file.txt'));
      expect(result.replacements, greaterThan(0));
    });

    test('root home directory is skipped and secrets are still redacted', () {
      const input = 'path a/b normal\napi_key=xyz789\n';
      final result = redactDiagnosticsText(input, homeDirectory: '/');

      expect(result.text, contains('path a/b normal'));
      expect(result.text, isNot(contains('a~')));
      expect(result.text, isNot(contains('~b')));
      expect(result.text, isNot(contains('xyz789')));
      expect(result.text, contains('api_key=<redacted>'));
      expect(result.replacements, greaterThan(0));
    });

    test('redacts URL userinfo, JSON-quoted keys, arbitrary Authorization schemes, broadened query params, and is idempotent', () {
      const input = '''
https://alice:topsecret@mirror.example.com/v1/models
wss://wsuser:wspass@asr.example.com/stream?appid=app123&access_token=at456&api_secret=as789&auth=au000&key=k111&X-Amz-Signature=sig222&X-Amz-Credential=cred333&X-Amz-Security-Token=st444&OSSAccessKeyId=oss555&date=Wed
ftp://ftpuser:ftppass@files.example.com/archive.tar
https://example.com/search?email=ok@example.com
Authorization: Digest username="bob", response="digest-secret"
Authorization: AWS4-HMAC-SHA256 Credential=aws-cred-secret
Authorization: CustomScheme raw-custom-secret
{"api_key": "json-key-1", "apiSecret": "json-sec-2", "accessToken": "json-tok-3", "password": "json-pw-4", "SSID": "HomeWiFi5G", "status": 401}
密码：my-wifi-pass
''';
      final first = redactDiagnosticsText(input, homeDirectory: _home);
      for (final secret in const <String>[
        'alice:topsecret',
        'wsuser:wspass',
        'ftpuser:ftppass',
        'app123',
        'at456',
        'as789',
        'au000',
        'k111',
        'sig222',
        'cred333',
        'st444',
        'oss555',
        'digest-secret',
        'aws-cred-secret',
        'raw-custom-secret',
        'json-key-1',
        'json-sec-2',
        'json-tok-3',
        'json-pw-4',
        'HomeWiFi5G',
        'my-wifi-pass',
      ]) {
        expect(first.text, isNot(contains(secret)), reason: secret);
      }
      expect(first.text, contains('https://<redacted>@mirror.example.com/v1/models'));
      expect(first.text, contains('wss://<redacted>@asr.example.com/stream'));
      expect(first.text, contains('ftp://<redacted>@files.example.com/archive.tar'));
      expect(first.text, contains('email=ok@example.com'));
      expect(first.text, contains('date=Wed'));
      expect(first.text, contains('"status": 401'));
      expect(first.text, contains('密码=<redacted>'));

      // Strict idempotency including Rule 8 (密码=<redacted>), userinfo, JSON keys, and Authorization.
      final second = redactDiagnosticsText(first.text, homeDirectory: _home);
      expect(second.text, first.text);
      expect(second.replacements, 0);
    });
  });

  group('DiagnosticsExporter.exportBundle', () {
    test('writes one redacted UTF-8 file with four ordered sections', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'soundcore-bridge.log'))
        ..writeAsStringSync('''
2026-12-15T08:00:00.000Z [Startup] origin=cold-start summaryAt=+5002ms helper.spawns=1
2026-12-15T08:00:01.000Z [Bridge] connected to 127.0.0.1:17890
2026-12-15T08:00:02.000Z HTTP 429 from upstream
Authorization: Bearer sk-bridge-123456
$_home/Library/Logs/soundcore-bridge.log
WiFi-1730000000000 SSID=OfficeAP password=bridgepass
device 11:22:33:44:55:66
''');
      final asrLog = File(p.join(dir.path, 'soundcore-asr.log'))
        ..writeAsStringSync('''
2026-12-15T08:00:07.000Z [ASR] probe ok api_key=asrkey123
2026-12-15T08:00:08.000Z token: asrtoken456 secret=asrsecret789 密码：hunter2
''');
      final destination = p.join(dir.path, 'diag.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => _audioStatus(),
        homeDirectory: _home,
        maxLinesPerLog: 100,
        maxBytesPerLog: 64 * 1024,
        clock: () => DateTime(2026, 12, 15, 9, 8, 7),
      );

      final result = await exporter.exportBundle(destinationPath: destination);

      expect(result.path, destination);
      final target = File(destination);
      expect(target.existsSync(), isTrue);
      expect(File('$destination.tmp').existsSync(), isFalse);
      final content = target.readAsStringSync();
      expect(result.bytes, target.lengthSync());
      expect(result.bytes, utf8.encode(content).length);
      expect(result.sections, ['startup', 'audioInput', 'bridgeLog', 'asrLog']);
      final headings = content
          .split('\n')
          .where((line) => line.startsWith('## '))
          .toList();
      expect(headings, [
        '## 启动耗时',
        '## 音频输入',
        '## 桥接日志',
        '## ASR 日志',
      ]);

      final bodies = _sectionBodies(content);
      expect(bodies, hasLength(4));
      expect(bodies[0], contains('[Startup] origin=cold-start'));
      expect(bodies[1], contains('supported'));
      expect(bodies[1], contains('pluginInstalled'));
      expect(bodies[1], contains('deviceId'));
      expect(bodies[1], contains('isDefault'));
      expect(bodies[1], contains('defaultInputName'));
      expect(bodies[1], contains('soundcore Work'));
      expect(bodies[2], contains('[Bridge] connected to 127.0.0.1:17890'));
      expect(bodies[3], contains('[ASR] probe ok'));

      expect(result.redactions, greaterThan(0));
      for (final secret in const [
        'sk-bridge-123456',
        'asrkey123',
        'asrtoken456',
        'asrsecret789',
        'hunter2',
        'bridgepass',
        'WiFi-1730000000000',
        'OfficeAP',
        '11:22:33:44:55:66',
        _home,
        _homePrefix,
      ]) {
        expect(content, isNot(contains(secret)));
      }
      expect(content, contains('HTTP 429'));
      expect(content, contains('2026-12-15T08:00:00.000Z'));
      expect(content, contains('[Bridge] connected to'));
    });

    test('directory destination uses timestamped filename and creates parents', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final outDir = Directory(p.join(dir.path, 'reports'))..createSync();
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
        clock: () => DateTime(2026, 12, 15, 9, 8, 7),
      );

      final result = await exporter.exportBundle(
        destinationPath: outDir.path,
      );

      expect(
        result.path,
        p.join(outDir.path, 'soundcore-diagnostics-20261215-090807.txt'),
      );
      expect(File(result.path).existsSync(), isTrue);
      expect(File('${result.path}.tmp').existsSync(), isFalse);

      final nestedTarget = p.join(dir.path, 'a', 'b', 'nested.txt');
      final nested = await exporter.exportBundle(
        destinationPath: nestedTarget,
      );
      expect(nested.path, nestedTarget);
      expect(File(nestedTarget).existsSync(), isTrue);
      expect(File('$nestedTarget.tmp').existsSync(), isFalse);
    });

    test('log tail is bounded by maxLinesPerLog', () async {
      final dir = _tempDir();
      final lines = List<String>.generate(
        1000,
        (i) => 'bridge-line-${(i + 1).toString().padLeft(4, '0')}',
      );
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('${lines.join('\n')}\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
        maxLinesPerLog: 50,
        maxBytesPerLog: 64 * 1024,
      );
      final destination = p.join(dir.path, 'diag.txt');

      await exporter.exportBundle(destinationPath: destination);
      final content = File(destination).readAsStringSync();
      final bridgeSection = _sectionBodies(content)[2];

      expect(bridgeSection, contains('bridge-line-1000'));
      expect(bridgeSection, contains('bridge-line-0951'));
      expect(bridgeSection, isNot(contains('bridge-line-0950')));
      expect(bridgeSection, isNot(contains('bridge-line-0001')));
    });

    test('missing and empty logs use placeholders without failing', () async {
      final dir = _tempDir();
      final destination = p.join(dir.path, 'missing.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: File(p.join(dir.path, 'missing-bridge.log')),
        asrLogFile: File(p.join(dir.path, 'missing-asr.log')),
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
      );

      final result = await exporter.exportBundle(
        destinationPath: destination,
      );
      expect(result.path, destination);
      final content = File(destination).readAsStringSync();
      final bodies = _sectionBodies(content);
      expect(bodies[0], contains('(文件不存在)'));
      expect(bodies[2], contains('(文件不存在)'));
      expect(bodies[3], contains('(文件不存在)'));

      final emptyBridge = File(p.join(dir.path, 'empty-bridge.log'))
        ..writeAsStringSync('');
      final emptyAsr = File(p.join(dir.path, 'empty-asr.log'))
        ..writeAsStringSync('');
      final emptyDestination = p.join(dir.path, 'empty.txt');
      final emptyExporter = DiagnosticsExporter(
        bridgeLogFile: emptyBridge,
        asrLogFile: emptyAsr,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
      );
      await emptyExporter.exportBundle(destinationPath: emptyDestination);
      final emptyBodies = _sectionBodies(
        File(emptyDestination).readAsStringSync(),
      );
      expect(emptyBodies[0], contains('(无 [Startup] 记录)'));
      expect(emptyBodies[2], contains('(空)'));
      expect(emptyBodies[3], contains('(空)'));
    });

    test('audio input snapshot failure (sync or async) uses a placeholder', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final failures = <Future<AudioInputStatus> Function()>[
        () async => throw StateError('async snapshot failure'),
        () => throw StateError('sync snapshot failure'),
      ];
      for (var i = 0; i < failures.length; i++) {
        final destination = p.join(dir.path, 'snapshot-$i.txt');
        final exporter = DiagnosticsExporter(
          bridgeLogFile: bridgeLog,
          asrLogFile: asrLog,
          audioInputSnapshot: failures[i],
          homeDirectory: _home,
        );
        final result = await exporter.exportBundle(
          destinationPath: destination,
        );
        expect(result.path, destination);
        final bodies = _sectionBodies(
          File(destination).readAsStringSync(),
        );
        expect(bodies[1], contains('(音频输入快照不可用)'));
      }
    });

    test('hung audio input snapshot uses placeholder after a bounded wait', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel(MethodChannelAudioInputService.channelName);
      final pendingReply = Completer<Object?>();
      messenger.setMockMethodCallHandler(channel, (call) => pendingReply.future);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        if (!pendingReply.isCompleted) pendingReply.complete(null);
      });

      final destination = p.join(dir.path, 'hung.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        homeDirectory: _home,
      );
      final result = await exporter.exportBundle(
        destinationPath: destination,
      ).timeout(const Duration(seconds: 6));

      expect(result.path, destination);
      expect(File(destination).existsSync(), isTrue);
      expect(File('$destination.tmp').existsSync(), isFalse);
      final bodies = _sectionBodies(File(destination).readAsStringSync());
      expect(bodies[0], contains('[Startup] origin=cold-start'));
      expect(bodies[1], contains('(音频输入快照不可用)'));
      expect(bodies[2], contains('[Startup] origin=cold-start'));
      expect(bodies[3], contains('[ASR] ready'));
    });

    test('production instance uses default logs, audio-input channel and home', () async {
      final dir = _tempDir();
      final asrLog = AsrService.instance.logFile;
      final root = AppPaths.debugRootOverride ?? AppPaths.debugFallbackRoot;
      expect(root, isNotNull);
      expect(
        p.isWithin(p.absolute(root!.path), p.absolute(asrLog.path)),
        isTrue,
        reason: 'default ASR log must resolve inside the isolated test root',
      );
      final home = Platform.environment['HOME'] ?? '';
      final redactableHome = home.isNotEmpty && home != '/';
      asrLog.parent.createSync(recursive: true);
      asrLog.writeAsStringSync(
        '[ASR] default-source-sentinel'
        '${redactableHome ? ' path=$home/Documents/rec.opus' : ''}\n',
      );

      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel(MethodChannelAudioInputService.channelName);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          return <String, Object?>{
            'supported': true,
            'pluginInstalled': true,
            'deviceID': 42,
            'isDefault': true,
            'defaultInputName': 'soundcore Work',
          };
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
      });

      final destination = p.join(dir.path, 'default.txt');
      final result = await DiagnosticsExporter.instance.exportBundle(
        destinationPath: destination,
      );

      expect(result.path, destination);
      expect(File(destination).existsSync(), isTrue);
      expect(File('$destination.tmp').existsSync(), isFalse);
      expect(calls.map((call) => call.method), ['status']);
      final content = File(destination).readAsStringSync();
      final bodies = _sectionBodies(content);
      expect(bodies, hasLength(4));
      expect(bodies[1], contains('defaultInputName: soundcore Work'));
      expect(bodies[1], contains('deviceId: 42'));
      expect(bodies[3], contains('default-source-sentinel'));
      if (redactableHome) {
        expect(content, isNot(contains(home)));
        expect(bodies[3], contains('~/Documents/rec.opus'));
      }
      final bridgeFile = BridgeService.instance.logFile;
      if (!bridgeFile.existsSync()) {
        expect(bodies[2], contains('(文件不存在)'));
      } else {
        expect(bodies[2], isNot(contains('(文件不存在)')));
      }
    });

    test('write failure throws FileSystemException and leaves no partial file', () async {
      final dir = _tempDir();
      final blocker = File(p.join(dir.path, 'blocker'))
        ..writeAsStringSync('not a directory');
      final destination = p.join(blocker.path, 'diag.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: File(p.join(dir.path, 'bridge.log')),
        asrLogFile: File(p.join(dir.path, 'asr.log')),
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: _home,
      );

      await expectLater(
        exporter.exportBundle(destinationPath: destination),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(destination).existsSync(), isFalse);
      expect(File('$destination.tmp').existsSync(), isFalse);
    });

    test('does not touch Keychain, audio-input, notification or Wi-Fi channels', () async {
      final dir = _tempDir();
      final bridgeLog = File(p.join(dir.path, 'bridge.log'))
        ..writeAsStringSync('[Startup] origin=cold-start\n');
      final asrLog = File(p.join(dir.path, 'asr.log'))
        ..writeAsStringSync('[ASR] ready\n');
      final calls = <String, int>{
        'soundcore/keychain': 0,
        'soundcore/audioInput': 0,
        'soundcore/notifications': 0,
        'soundcore/wifi': 0,
      };
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final channelName in calls.keys) {
        messenger.setMockMethodCallHandler(
          MethodChannel(channelName),
          (call) async {
            calls[channelName] = (calls[channelName] ?? 0) + 1;
            return null;
          },
        );
      }
      addTearDown(() {
        for (final channelName in calls.keys) {
          messenger.setMockMethodCallHandler(MethodChannel(channelName), null);
        }
      });

      expect(DiagnosticsExporter.instance, isNotNull);
      final destination = p.join(dir.path, 'isolated.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => _audioStatus(),
        homeDirectory: _home,
      );
      final result = await exporter.exportBundle(
        destinationPath: destination,
      );

      expect(result.path, destination);
      expect(calls.values, everyElement(0));
    });
  });
}
