// End-to-end regression coverage for Wi-Fi export cancellation, ASR
// configuration handling and recording interface state.
//
// Every loopback server binds port 0; no test contacts a real device, the
// production PcmTap port or the user's keychain.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, listEquals;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/settings_surface_isolation.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late File _asrJournalFile;

Future<void> _until(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  if (condition()) return;
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

Future<void> _deletePath(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      await File(path).delete();
    }
  } catch (_) {}
}

Future<void> _resetRootArtifacts() async {
  await _deletePath(_root.exportsDir.path);
  for (final path in <String>[
    _root.transcriptsFile.path,
    '${_root.transcriptsFile.path}.tmp',
    _root.settingsFile.path,
    '${_root.settingsFile.path}.tmp',
    _root.deviceFile.path,
    _asrJournalFile.path,
    '${_asrJournalFile.path}.tmp',
    p.join(_root.root.path, AppPaths.appDirName, 'take_identity.json'),
    p.join(_root.root.path, AppPaths.appDirName, 'take_identity.json.bak'),
    p.join(_root.root.path, AppPaths.appDirName, 'take_identity.json.tmp'),
    p.join(
      _root.root.path,
      AppPaths.appDirName,
      'wifi_export_journal.json',
    ),
  ]) {
    await _deletePath(path);
  }
}

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() async {
    await _deletePath(dir.path);
  });
  return dir;
}

String _writeTestWav(String name, {int frames = 2}) {
  final dir = _tempDir('wifi_asr_ui_wav_');
  final file = File(p.join(dir.path, name));
  file.writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  return file.path;
}

List<({String key, String marker})> _invalidKeys(int tag) {
  final marker = 'LEAK$tag';
  return <({String key, String marker})>[
    (key: '$marker-A KEY', marker: '$marker-A'),
    (key: '$marker-B\tKEY', marker: '$marker-B'),
    (key: '$marker-C\nKEY', marker: '$marker-C'),
    (key: '$marker-D\rKEY', marker: '$marker-D'),
    (key: '$marker-E\u0000KEY', marker: '$marker-E'),
    (key: '$marker-F\u007fKEY', marker: '$marker-F'),
    (key: '$marker-G密钥', marker: '$marker-G'),
    (key: '$marker-H😀', marker: '$marker-H'),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test installs a mocked HttpClient answering 400. Restore the real
  // client for the loopback servers bound to port 0 below.
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('wifi_asr_ui_regression_');
    _asrJournalFile = File(
      p.join(_root.root.path, AppPaths.appDirName, 'asr_secret_save.json'),
    );
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    AsrSecretSaveJournal.debugFileOverride = _asrJournalFile;
  });

  tearDownAll(() async {
    try {
      await AsrService.instance.stop();
    } catch (_) {}
    await TakeIdentityStore.debugDrainPendingWrites();
    AppSettingsStore.debugFileOverride = null;
    AsrSecretSaveJournal.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    await _resetRootArtifacts();
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    AsrSecretSaveJournal.debugFileOverride = _asrJournalFile;
  });

  tearDown(clearSettingsSurfaceIsolation);

  group('ASR API key header safety and redaction', () {
    test(
      'saving an ASR key with illegal header characters is rejected before any write',
      () async {
        const base = 'https://example.invalid';
        const old = AsrSettings(
          baseUrl: base,
          model: 'old-model',
          mode: AsrMode.batch,
        );
        final dir = _tempDir('wifi_asr_ui_journal_');
        final journal = File(p.join(dir.path, 'journal.json'));

        for (final entry in _invalidKeys(1)) {
          AsrSecretSaveJournal.debugFileOverride = journal;
          final store = RecordingSecretStore();
          final http = RecordingHttpClient();
          final logs = <String>[];
          var saves = 0;
          final service = AsrService.forTesting(
            settingsLoader: () async => old,
            settingsSaver: (_) async {
              saves++;
            },
            secretStore: store,
            httpClient: http,
            saveJournal: AsrSecretSaveJournal(),
            logSink: logs.add,
          );
          await service.loadSettings();

          final result = await service.applySettings(
            old.copyWith(enabled: true),
            apiKey: entry.key,
          );

          expect(
            result.ok,
            isFalse,
            reason: 'illegal key (${entry.marker}) must be rejected',
          );
          expect(result.message, contains('API Key'));
          expect(
            result.message,
            anyOf(contains('字符'), contains('格式')),
            reason: 'rejection must explain the header character rule',
          );
          expect(result.message, isNot(contains(entry.marker)));
          expect(result.message, isNot(contains('Bearer')));
          expect(result.settings.baseUrl, old.baseUrl);
          expect(result.settings.apiKeyRef, isNull);
          expect(saves, 0, reason: 'invalid key must not reach the settings saver');
          expect(store.writeCalls, 0);
          expect(store.written, isEmpty);
          expect(http.gets, isEmpty);
          expect(http.uploads, isEmpty);
          expect(logs.join('\n'), isNot(contains(entry.marker)));
          expect(
            await journal.exists(),
            isFalse,
            reason: 'a rejected key must not create a save journal',
          );
          await service.dispose();
        }

        AsrSecretSaveJournal.debugFileOverride = _asrJournalFile;
        final valid = '  ${'A' * 180}  ';
        final validStore = RecordingSecretStore();
        var validSaves = 0;
        final validService = AsrService.forTesting(
          settingsLoader: () async => old,
          settingsSaver: (_) async {
            validSaves++;
          },
          secretStore: validStore,
          httpClient: RecordingHttpClient(),
          logSink: (_) {},
        );
        await validService.loadSettings();
        final saved = await validService.applySettings(
          old.copyWith(enabled: true, baseUrl: 'https://example.invalid'),
          apiKey: valid,
        );
        expect(saved.ok, isTrue, reason: 'long visible ASCII key stays valid');
        expect(saved.settings.apiKeyRef, isNotNull);
        expect(validSaves, 1);
        expect(validStore.written, <String>['A' * 180]);
        await validService.dispose();
      },
    );

    test(
      'ASR HTTP and WebSocket clients reject invalid keys before connecting',
      () async {
        var requests = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          requests++;
          final isStream = request.uri.path == '/v1/stream';
          request.response.statusCode = isStream ? 400 : 200;
          request.response.persistentConnection = false;
          request.response.headers.contentType = ContentType.json;
          try {
            request.response.write(isStream ? 'no' : '{"text":"ok"}');
            await request.response.close();
          } catch (_) {}
        });
        final http = AsrHttpClient();
        addTearDown(http.close);

        Future<void> expectRejected(
          Future<Object?> Function() action,
          String marker,
        ) async {
          Object? error;
          try {
            await action();
          } catch (e) {
            error = e;
          }
          expect(
            error,
            isNotNull,
            reason: 'invalid key containing $marker must be rejected',
          );
          expect(error, isA<AsrTransportException>(), reason: '$error');
          final text = '$error';
          expect(text, isNot(contains(marker)));
          expect(text, isNot(contains('Bearer')));
          expect(
            requests,
            0,
            reason: 'a rejected key must never open a connection',
          );
        }

        for (final entry in _invalidKeys(2)) {
          requests = 0;
          final base = Uri.parse('http://127.0.0.1:${server.port}');
          await expectRejected(
            () => http.get(
              base.replace(path: '/health'),
              bearer: entry.key,
              timeout: const Duration(seconds: 2),
            ),
            entry.marker,
          );
          await expectRejected(
            () => http.transcribeWav(
              base.replace(path: '/v1/audio/transcriptions'),
              wavBytes: buildWav16k(pcm16(120)),
              bearer: entry.key,
              model: 'm',
              language: 'zh',
              timeout: const Duration(seconds: 2),
            ),
            entry.marker,
          );
          await expectRejected(
            () => probeAsrWebSocket(
              base.replace(scheme: 'ws', path: '/v1/stream'),
              bearer: entry.key,
              timeout: const Duration(seconds: 2),
            ),
            entry.marker,
          );
        }
      },
    );

    test(
      'transcription test rejects an invalid form key before uploading',
      () async {
        const base = 'https://example.invalid';
        const settings = AsrSettings(
          baseUrl: base,
          mode: AsrMode.batch,
        );
        for (final entry in _invalidKeys(3)) {
          final http = RecordingHttpClient(
            onTranscribe: (_, _, _, _, _) async => 'should not run',
          );
          final logs = <String>[];
          final service = AsrService.forTesting(
            settingsLoader: () async => settings,
            secretStore: RecordingSecretStore(),
            httpClient: http,
            logSink: logs.add,
          );
          await service.loadSettings();

          final result = await service.testTranscription(
            baseUrl: base,
            model: 'm',
            language: 'zh',
            timeoutMs: 5000,
            apiKey: entry.key,
          );

          expect(
            result.kind,
            AsrTranscriptionTestKind.keyUnavailable,
            reason: 'illegal key (${entry.marker}) must be refused',
          );
          expect(result.message, contains('API Key'));
          expect(
            result.message,
            anyOf(contains('字符'), contains('格式')),
          );
          expect(result.message, isNot(contains(entry.marker)));
          expect(result.message, isNot(contains('Bearer')));
          expect(http.uploads, isEmpty);
          expect(http.gets, isEmpty);
          expect(logs.join('\n'), isNot(contains(entry.marker)));
          await service.dispose();
        }

        final anonymousHttp = RecordingHttpClient(
          onTranscribe: (_, _, _, _, _) async => '匿名文本',
        );
        final anonymous = AsrService.forTesting(
          settingsLoader: () async => settings,
          secretStore: RecordingSecretStore(),
          httpClient: anonymousHttp,
          logSink: (_) {},
        );
        await anonymous.loadSettings();
        final ok = await anonymous.testTranscription(
          baseUrl: base,
          model: 'm',
          language: 'zh',
          timeoutMs: 5000,
          apiKey: '',
        );
        expect(
          ok.kind,
          AsrTranscriptionTestKind.success,
          reason: 'anonymous servers remain usable with an empty key',
        );
        expect(anonymousHttp.uploads, hasLength(1));
        expect(anonymousHttp.uploads.single.bearer, isNull);
        await anonymous.dispose();
      },
    );

    test(
      'a stored invalid key is refused by local open, probe and transcription test without network calls',
      () async {
        const base = 'https://example.invalid';
        for (final entry in _invalidKeys(4)) {
          final http = RecordingHttpClient(
            onGet: (_, _) async =>
                AsrHttpResult(statusCode: 200, body: utf8.encode('{}')),
            onTranscribe: (_, _, _, _, _) async => 'should not run',
          );
          final store = RecordingSecretStore(initial: entry.key);
          final logs = <String>[];
          final service = AsrService.forTesting(
            settingsLoader: () async => const AsrSettings(
              enabled: true,
              baseUrl: base,
              apiKeyRef: AsrSettings.apiKeyRefKeychain,
              mode: AsrMode.batch,
              timeoutMs: 3000,
            ),
            secretStore: store,
            httpClient: http,
            logSink: logs.add,
          );
          await service.loadSettings();

          for (var attempt = 0; attempt < 2; attempt++) {
            final open = await service.openLocalTranscription();
            expect(
              open.isReady,
              isFalse,
              reason: 'stored illegal key (${entry.marker}) cannot open a client',
            );
            final reason = open.unavailableReason ?? '';
            expect(reason, contains('API Key'));
            expect(
              reason,
              anyOf(contains('字符'), contains('格式')),
            );
            expect(reason, isNot(contains(entry.marker)));
            expect(reason, isNot(contains('Bearer')));
          }

          final probe = await service.probe();
          expect(probe.available, isFalse);
          expect(probe.reason, contains('API Key'));
          expect(
            probe.reason,
            anyOf(contains('字符'), contains('格式')),
          );
          expect(probe.reason, isNot(contains(entry.marker)));
          expect(service.healthDetail.value ?? '', isNot(contains(entry.marker)));

          final tested = await service.testTranscription(
            baseUrl: base,
            model: 'm',
            language: 'zh',
            timeoutMs: 3000,
          );
          expect(tested.kind, AsrTranscriptionTestKind.keyUnavailable);
          expect(tested.message, contains('API Key'));
          expect(tested.message, isNot(contains(entry.marker)));

          expect(http.gets, isEmpty);
          expect(http.uploads, isEmpty);
          expect(logs.join('\n'), isNot(contains(entry.marker)));
          await service.dispose();
        }
      },
    );

    test(
      'a real HTTP header FormatException for a stored key is redacted from probe state and logs',
      () async {
        var requests = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          requests++;
          request.response.statusCode = 200;
          request.response.persistentConnection = false;
          request.response.headers.contentType = ContentType.json;
          try {
            request.response.write('{}');
            await request.response.close();
          } catch (_) {}
        });

        const head = 'HEAD-LEAK';
        const tail = 'TAIL-LEAK';
        final key = '$head\n$tail';
        final logs = <String>[];
        final service = AsrService.forTesting(
          settingsLoader: () async => AsrSettings(
            enabled: true,
            baseUrl: 'http://127.0.0.1:${server.port}',
            apiKeyRef: AsrSettings.apiKeyRefKeychain,
            mode: AsrMode.batch,
            timeoutMs: 3000,
          ),
          secretStore: RecordingSecretStore(initial: key),
          logSink: logs.add,
        );
        await service.loadSettings();

        final result = await service.probe();

        expect(result.available, isFalse);
        for (final text in <String>[
          result.reason ?? '',
          service.healthDetail.value ?? '',
          logs.join('\n'),
        ]) {
          expect(text, isNot(contains(head)));
          expect(text, isNot(contains(tail)));
          expect(text, isNot(contains('Bearer $head')));
          expect(text, isNot(contains('FormatException')));
        }
        expect(result.reason, contains('API Key'));
        expect(
          result.reason,
          anyOf(contains('字符'), contains('格式')),
        );
        expect(requests, 0);
        await service.dispose();
      },
    );

    test(
      'probe and start redact injected header failures instead of echoing the key',
      () async {
        const key = 'sk-probe-secret-7788';
        const tail = 'TAIL-PROBE-7788';
        final value = 'Bearer $key\n$tail';
        final injected = FormatException(
          'Invalid HTTP header field value: ${jsonEncode(value)}',
          value,
          value.indexOf('\n'),
        );
        RecordingHttpClient failing() => RecordingHttpClient(
          onGet: (_, _) async => throw injected,
        );

        final probeLogs = <String>[];
        final probeService = AsrService.forTesting(
          settingsLoader: () async => const AsrSettings(
            enabled: true,
            baseUrl: 'https://example.invalid',
            apiKeyRef: AsrSettings.apiKeyRefKeychain,
            mode: AsrMode.batch,
            timeoutMs: 3000,
          ),
          secretStore: RecordingSecretStore(initial: key),
          httpClient: failing(),
          logSink: probeLogs.add,
        );
        await probeService.loadSettings();
        final probe = await probeService.probe();
        expect(probe.available, isFalse);
        for (final text in <String>[
          probe.reason ?? '',
          probeService.healthDetail.value ?? '',
          probeLogs.join('\n'),
        ]) {
          expect(text, isNot(contains(key)));
          expect(text, isNot(contains(tail)));
          expect(text, isNot(contains('Bearer sk-')));
        }
        await probeService.dispose();

        final startLogs = <String>[];
        final startService = AsrService.forTesting(
          settingsLoader: () async => const AsrSettings(
            enabled: true,
            baseUrl: 'https://example.invalid',
            apiKeyRef: AsrSettings.apiKeyRefKeychain,
            mode: AsrMode.batch,
            timeoutMs: 3000,
          ),
          secretStore: RecordingSecretStore(initial: key),
          httpClient: failing(),
          logSink: startLogs.add,
        );
        await startService.loadSettings();
        startService.start();
        await _until(
          () => startService.health.value == AsrServiceHealth.failed,
          reason: 'start failure lands on failed',
        );
        for (final text in <String>[
          startService.healthDetail.value ?? '',
          startLogs.join('\n'),
        ]) {
          expect(text, isNot(contains(key)));
          expect(text, isNot(contains(tail)));
          expect(text, isNot(contains('Bearer sk-')));
        }
        await startService.dispose();
      },
    );

    test(
      'local transcription failures do not echo the API key',
      () async {
        const key = 'sk-local-secret-4321';
        const tail = 'TAIL-LOCAL-4321';
        final value = 'Bearer $key\n$tail';
        final injected = FormatException(
          'Invalid HTTP header field value: ${jsonEncode(value)}',
          value,
          value.indexOf('\n'),
        );
        final path = _writeTestWav('1700000901.wav');

        Object? failure;
        try {
          await const LocalTranscriptionService().transcribe(
            path: path,
            settings: const AsrSettings(
              baseUrl: 'https://example.invalid',
              mode: AsrMode.batch,
              chunkSeconds: 1,
              timeoutMs: 7000,
            ),
            upload: (_) async => throw AsrTransportException(
              AsrTransportFailure.network,
              injected.toString(),
            ),
          );
        } catch (error) {
          failure = error;
        }
        expect(failure, isA<LocalTranscriptionFailure>());
        final message = (failure! as LocalTranscriptionFailure).message;
        expect(message, isNot(contains(key)));
        expect(message, isNot(contains(tail)));
        expect(message, isNot(contains('Bearer sk-local')));
      },
    );

    test(
      'controller local transcription failures do not echo the API key',
      () async {
        const key = 'sk-ctrl-local-4321';
        const tail = 'TAIL-CTRL-4321';
        final value = 'Bearer $key\n$tail';
        final injected = FormatException(
          'Invalid HTTP header field value: ${jsonEncode(value)}',
          value,
          value.indexOf('\n'),
        );
        final path = p.join(_root.exportsDir.path, '1700000902.wav');
        await _root.exportsDir.create(recursive: true);
        File(path).writeAsBytesSync(
          wavForOpus(2 * opusFrameBytes),
          flush: true,
        );
        final asr = _LocalAsr(
          settingsLoader: () async => const AsrSettings(
            enabled: false,
            baseUrl: 'https://example.invalid',
            apiKeyRef: AsrSettings.apiKeyRefKeychain,
            mode: AsrMode.batch,
            chunkSeconds: 1,
            timeoutMs: 7000,
            model: 'm',
          ),
          secretStore: RecordingSecretStore(initial: key),
          httpClient: RecordingHttpClient(
            onTranscribe: (_, _, _, _, _) async => throw injected,
          ),
        );
        final controller = RecorderController(
          loadPersistedState: false,
          ble: _NoopBle(),
          asrService: asr,
          persistedDeviceLoader: () async =>
              (bound: false, device: null, info: null),
          audioProfileSink: (_) async {},
        );
        addTearDown(asr.dispose);
        addTearDown(controller.dispose);
        await controller.loadAsrSettings();

        final outcome = await controller
            .transcribeLocalExport(path)
            .timeout(const Duration(seconds: 5));

        expect(outcome.status, LocalTranscriptionStatus.failed);
        expect(outcome.message, isNot(contains(key)));
        expect(outcome.message, isNot(contains(tail)));
        expect(outcome.message, isNot(contains('Bearer sk-ctrl')));
      },
    );

    test(
      'diagnostics redaction covers header FormatException shapes idempotently',
      () {
        String formatFailure(String value, int offset) => FormatException(
          'Invalid HTTP header field value: ${jsonEncode(value)}',
          value,
          offset,
        ).toString();

        final cases = <({String label, String raw, String markerA, String markerB})>[
          (
            label: 'newline value, caret in first line',
            raw: formatFailure('Bearer HEAD-LEAK\nTAIL-LEAK', 12),
            markerA: 'HEAD-LEAK',
            markerB: 'TAIL-LEAK',
          ),
          (
            label: 'newline value, caret on second line',
            raw: formatFailure(
              'Bearer LINE-ONE\nLINE-TWO',
              'Bearer LINE-ONE\nLINE-TWO'.indexOf('LINE-TWO'),
            ),
            markerA: 'LINE-ONE',
            markerB: 'LINE-TWO',
          ),
          (
            label: 'quoted and backslash value',
            raw: formatFailure(
              'Bearer QUOTE-LEAK"TAIL-LEAK\\END-LEAK',
              20,
            ),
            markerA: 'QUOTE-LEAK',
            markerB: 'TAIL-LEAK',
          ),
          (
            label: 'second-escaped JSON embedding',
            raw: '{"error":${jsonEncode(formatFailure('Bearer JSON-LEAK\nJSON-TAIL', 12))}}',
            markerA: 'JSON-LEAK',
            markerB: 'JSON-TAIL',
          ),
          (
            label: 'authorization header with spaced token',
            raw: 'Authorization: Bearer AUTH-HEAD AUTH-TAIL',
            markerA: 'AUTH-HEAD',
            markerB: 'AUTH-TAIL',
          ),
          (
            label: 'line-start bearer with spaced token',
            raw: 'Bearer STAND-HEAD STAND-TAIL',
            markerA: 'STAND-HEAD',
            markerB: 'STAND-TAIL',
          ),
          (
            label: 'quoted bearer with spaces',
            raw: 'Bearer "QUOTED-HEAD QUOTED-TAIL"',
            markerA: 'QUOTED-HEAD',
            markerB: 'QUOTED-TAIL',
          ),
        ];

        for (final entry in cases) {
          final raw = '2026-12-15T08:00:00.000Z [ASR] probe failed: ${entry.raw}\n';
          final first = redactDiagnosticsText(raw, homeDirectory: '');
          expect(
            first.replacements,
            greaterThan(0),
            reason: '${entry.label}: redaction must trigger',
          );
          expect(
            first.text,
            isNot(contains(entry.markerA)),
            reason: entry.label,
          );
          expect(
            first.text,
            isNot(contains(entry.markerB)),
            reason: entry.label,
          );
          final second = redactDiagnosticsText(first.text, homeDirectory: '');
          expect(
            second.text,
            first.text,
            reason: '${entry.label}: redaction must be idempotent',
          );
          expect(
            second.replacements,
            0,
            reason: '${entry.label}: second pass must be a no-op',
          );
        }

        final short = redactDiagnosticsText(
          'short Bearer abc tail\nnext\n',
          homeDirectory: '',
        );
        expect(short.text, 'short Bearer abc tail\nnext\n');
        expect(short.replacements, 0);
        final auth = redactDiagnosticsText(
          'Authorization: Bearer auth-token-123456\n',
          homeDirectory: '',
        );
        expect(auth.text, 'Authorization: Bearer <redacted>\n');
        expect(auth.replacements, 1);
        final again = redactDiagnosticsText(auth.text, homeDirectory: '');
        expect(again.text, auth.text);
        expect(again.replacements, 0);
      },
    );
  });

  group('Wi-Fi export cancellation session isolation', () {
    test(
      'cancelling an old transfer leaves the newer SoftAP session and its progress intact',
      () async {
        final stalled = await _StalledWsServer.start();
        addTearDown(stalled.close);
        final ble = _WifiBle();
        addTearDown(ble.dispose);
        final service = WifiExportService(
          blePackets: ble.stream,
          bleWrite: ble.write,
        );
        addTearDown(service.dispose);

        await _root.exportsDir.create(recursive: true);
        final committed = File(
          p.join(_root.exportsDir.path, '1700001009.opus'),
        );
        final sentinel = List<int>.generate(64, (index) => index ^ 0x5A);
        await committed.writeAsBytes(sentinel, flush: true);

        final oldTransfer = service.transferFiles(
          endpoint: WifiEndpoint(
            ssid: 'WiFi-old',
            password: 'old',
            ip: '127.0.0.1',
            port: stalled.port,
          ),
          files: <OfflineFileEntry>[
            OfflineFileEntry(fileId: 1700001001, sizeBytes: 20),
          ],
          useSsl: false,
        )..ignore();
        await _until(
          () =>
              stalled.requests >= 1 &&
              service.current.phase == ExportPhase.connectingWs,
          reason: 'old transfer is dialing the stalled device',
        );

        ble.gateCloses = Completer<void>();
        final cancelled = service.cancel();
        final newOpen = service.openSoftAp(
          ssid: 'WiFi-new',
          password: 'pw',
          timeout: const Duration(seconds: 2),
          startupDelay: Duration.zero,
        )..ignore();
        await cancelled;
        await _until(
          () => ble.openWrites == 1 && ble.hasListener,
          reason: 'new session waits for 1A05 with its own listener',
        );

        ble.gateCloses!.complete();
        ble.gateCloses = null;
        final oldSaved = await oldTransfer.timeout(
          const Duration(seconds: 6),
        );
        expect(oldSaved, isEmpty, reason: 'cancelled transfer saves nothing');
        expect(
          ble.closeAttempts,
          lessThanOrEqualTo(1),
          reason: 'old cancel and old finally must not send duplicate close frames',
        );
        expect(
          service.current.phase,
          ExportPhase.openingSoftAp,
          reason: 'stale completion must not rewrite the newer session progress',
        );
        expect(service.current.error, isNull);

        ble.emitWifiReady();
        final endpoint = await newOpen.timeout(const Duration(seconds: 2));
        expect(endpoint.ssid, 'WiFi-new');
        expect(service.current.phase, ExportPhase.awaitJoin);
        expect(service.current.message, contains('WiFi-new'));
        expect(service.current.error, isNull);
        expect(
          await committed.readAsBytes(),
          sentinel,
          reason: 'cancelling must not touch already committed local files',
        );
      },
    );

    test(
      'repeated cancel closes the device Wi-Fi at most once',
      () async {
        final ble = _WifiBle();
        addTearDown(ble.dispose);
        final service = WifiExportService(
          blePackets: ble.stream,
          bleWrite: ble.write,
        );
        addTearDown(service.dispose);

        await service.cancel();
        await _until(
          () => ble.closeAttempts >= 1,
          reason: 'first cancel issues closeWifiMode',
        );
        await service.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(ble.closeAttempts, 1);
        expect(service.current.phase, ExportPhase.idle);
        expect(service.current.error, isNull);
      },
    );

    test(
      'a late cancel does not overwrite a fresh export started after it',
      () async {
        final ble = _ControllerBle();
        final wifi = _TestWifi();
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        final controller = _ExportController(ble: ble, wifi: wifi)
          ..connected = true
          ..encryptReady = true
          ..bound = true
          ..autoRealtime = false
          ..phase = AppPhase.ready;
        addTearDown(controller.dispose);
        final fileId = 1700001010;
        controller.files = <OfflineFileEntry>[
          OfflineFileEntry(fileId: fileId, sizeBytes: 20),
        ];

        final first = await controller.beginWifiExport();
        expect(first, isNotNull);
        expect(controller.phase, AppPhase.busy);
        expect(controller.exportProgress.endpoint, isNotNull);

        wifi.cancelGate = Completer<void>();
        addTearDown(() {
          final gate = wifi.cancelGate;
          if (gate != null && !gate.isCompleted) gate.complete();
        });
        final lateCancel = controller.cancelWifiExport();
        await _until(
          () => wifi.cancelCalls == 1,
          reason: 'first cancel is in flight',
        );

        final second = await controller
            .beginWifiExport()
            .timeout(const Duration(seconds: 2));
        expect(second, isNotNull);
        await _until(
          () => controller.exportProgress.endpoint != null,
          reason: 'newer export endpoint published',
        );
        final newerStatus = controller.statusMessage;
        expect(newerStatus, contains('WiFi-test'));
        expect(controller.phase, AppPhase.busy);

        wifi.cancelGate!.complete();
        wifi.cancelGate = null;
        await lateCancel.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 10));

        expect(
          controller.phase,
          AppPhase.busy,
          reason: 'a stale cancel must not reset the newer export phase',
        );
        expect(
          controller.statusMessage,
          newerStatus,
          reason: 'a stale cancel must not overwrite the newer status copy',
        );
        expect(controller.statusMessage, isNot('已取消导出'));

        await controller.continueWifiExport().timeout(const Duration(seconds: 2));
        expect(wifi.transferFilesCalls, 1);
        expect(wifi.lastTransferFileIds, <int>[fileId]);
      },
    );
  });

  group('pending Wi-Fi resume excludes new recordings', () {
    WifiExportPlan planFor(int fileId) => WifiExportPlan(
      targetDir: _root.exportsDir.path,
      items: <WifiExportPlanItem>[
        WifiExportPlanItem(fileId: fileId, payloadBytes: 160),
      ],
    );

    _ExportController makeController({
      required _ControllerBle ble,
      required _TestWifi wifi,
      bool encryptReady = true,
      TakeIdentityStore? takeIdentityStore,
    }) {
      final controller = _ExportController(
        ble: ble,
        wifi: wifi,
        takeIdentityStore: takeIdentityStore,
      )
        ..connected = true
        ..bound = true
        ..encryptReady = encryptReady
        ..autoRealtime = false
        ..phase = AppPhase.ready;
      addTearDown(controller.dispose);
      return controller;
    }

    test(
      'resume stays busy and refuses recording after the shared handshake succeeds',
      () async {
        final ble = _ControllerBle()
          ..autoRespondDeviceInfo = true
          ..deviceInfoRecording = false;
        final wifi = _TestWifi()..callOnConfigured = false;
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        final controller = makeController(
          ble: ble,
          wifi: wifi,
          encryptReady: false,
        );
        addTearDown(wifi.forceClose);
        final fileId = 1700002001;
        wifi.nextPlan = planFor(fileId);
        wifi.openGate = Completer<void>();
        controller.handshakeGate = Completer<void>();
        controller.handshakeResult = true;

        final pending = controller.continuePendingWifiExport();
        await _until(
          () => controller.handshakeCalls == 1,
          reason: 'shared handshake entered',
        );
        expect(controller.phase, AppPhase.busy);
        expect(controller.canStartRecording, isFalse);

        controller.handshakeGate!.complete();
        await _until(
          () => wifi.openCalls == 1,
          reason: 'SoftAP open entered after handshake',
        );

        expect(
          controller.phase,
          AppPhase.busy,
          reason: 'resume restores busy after the handshake publishes ready',
        );
        expect(controller.canStartRecording, isFalse);
        final started = await controller.startRecord();
        expect(started, isFalse);
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, isNotNull);
        expect(controller.errorMessage, contains('正在导出录音'));
        expect(controller.errorMessage, isNot(contains('设备已在录音')));

        await controller.requestRecordingFromShortcut();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));

        final cancel = controller.cancelWifiExport();
        await cancel.timeout(const Duration(seconds: 2));
        await pending.timeout(const Duration(seconds: 2));
        expect(controller.phase, AppPhase.ready);
        expect(controller.canStartRecording, isTrue);

        wifi.openGate = Completer<void>();
        final retry = controller.continuePendingWifiExport();
        await _until(
          () => wifi.openCalls == 2,
          reason: 'cancelled resume can be retried',
        );
        expect(controller.phase, AppPhase.busy);
        final cancelRetry = controller.cancelWifiExport();
        await cancelRetry.timeout(const Duration(seconds: 2));
        await retry.timeout(const Duration(seconds: 2));
      },
    );

    test(
      'resume stays busy and refuses recording after the shared handshake fails',
      () async {
        final ble = _ControllerBle()
          ..autoRespondDeviceInfo = true
          ..deviceInfoRecording = false;
        final wifi = _TestWifi()..callOnConfigured = false;
        addTearDown(ble.dispose);
        addTearDown(wifi.forceClose);
        addTearDown(wifi.close);
        final controller = makeController(
          ble: ble,
          wifi: wifi,
          encryptReady: false,
        );
        final fileId = 1700002002;
        wifi.nextPlan = planFor(fileId);
        wifi.openGate = Completer<void>();
        controller.handshakeGate = Completer<void>();
        controller.handshakeResult = false;

        final pending = controller.continuePendingWifiExport();
        await _until(
          () => controller.handshakeCalls == 1,
          reason: 'shared handshake entered',
        );
        controller.handshakeGate!.complete();
        await _until(
          () => wifi.openCalls == 1,
          reason: 'SoftAP open entered after handshake failure',
        );

        expect(
          controller.phase,
          AppPhase.busy,
          reason: 'failed handshake must not release the export window',
        );
        expect(controller.canStartRecording, isFalse);
        final started = await controller.startRecord();
        expect(started, isFalse);
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));

        final cancel = controller.cancelWifiExport();
        await cancel.timeout(const Duration(seconds: 2));
        await pending.timeout(const Duration(seconds: 2));
      },
    );

    test(
      'resume excludes recording while the resume journal is still loading',
      () async {
        final ble = _ControllerBle()
          ..autoRespondDeviceInfo = true
          ..deviceInfoRecording = false;
        final wifi = _TestWifi()..callOnConfigured = false;
        addTearDown(ble.dispose);
        addTearDown(wifi.forceClose);
        addTearDown(wifi.close);
        final controller = makeController(ble: ble, wifi: wifi);
        final fileId = 1700002003;
        wifi.nextPlan = planFor(fileId);
        wifi.pendingBatchGate = Completer<void>();

        final pending = controller.continuePendingWifiExport();
        await _until(
          () => wifi.pendingBatchCalls == 1,
          reason: 'resume journal load entered',
        );
        expect(
          controller.phase,
          AppPhase.ready,
          reason: 'the published phase stays ready during the journal await',
        );
        expect(
          controller.canStartRecording,
          isFalse,
          reason: 'the preparation window must already exclude a new take',
        );
        final started = await controller.startRecord();
        expect(started, isFalse);
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));

        await controller.requestRecordingFromShortcut();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));

        wifi.openGate = Completer<void>();
        wifi.pendingBatchGate!.complete();
        wifi.pendingBatchGate = null;
        await _until(
          () => wifi.openCalls == 1,
          reason: 'SoftAP open entered after journal resolved',
        );
        expect(controller.phase, AppPhase.busy);
        expect(controller.canStartRecording, isFalse);

        final cancel = controller.cancelWifiExport();
        await cancel.timeout(const Duration(seconds: 2));
        await pending.timeout(const Duration(seconds: 2));
        expect(controller.phase, AppPhase.ready);
      },
    );

    test(
      'fresh export preparation refuses startRecording and shortcut with export copy',
      () async {
        final ble = _ControllerBle()
          ..autoRespondDeviceInfo = true
          ..deviceInfoRecording = false;
        final wifi = _TestWifi()..callOnConfigured = false;
        addTearDown(ble.dispose);
        addTearDown(wifi.forceClose);
        addTearDown(wifi.close);
        final controller = makeController(ble: ble, wifi: wifi);
        final fileId = 1700002004;
        controller.files = <OfflineFileEntry>[
          OfflineFileEntry(fileId: fileId, sizeBytes: 20),
        ];
        wifi.openGate = Completer<void>();

        final begin = controller.beginWifiExport();
        await _until(
          () => wifi.openCalls == 1,
          reason: 'SoftAP open entered during preparation',
        );
        expect(controller.phase, AppPhase.busy);
        expect(controller.canStartRecording, isFalse);

        final started = await controller.startRecord();
        expect(started, isFalse);
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));

        await controller.requestRecordingFromShortcut();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));

        wifi.openGate!.complete();
        wifi.openGate = null;
        await begin.timeout(const Duration(seconds: 2));
        expect(controller.phase, AppPhase.busy);
        await controller.cancelWifiExport().timeout(const Duration(seconds: 2));
      },
    );

    test(
      'export start during the idle probe aborts with export copy and never sends start',
      () async {
        final ble = _ControllerBle()..autoRespondDeviceInfo = false;
        final wifi = _TestWifi()..callOnConfigured = false;
        addTearDown(ble.dispose);
        addTearDown(wifi.forceClose);
        addTearDown(wifi.close);
        final controller = makeController(ble: ble, wifi: wifi);
        controller.files = <OfflineFileEntry>[
          OfflineFileEntry(fileId: 1700002005, sizeBytes: 20),
        ];
        wifi.openGate = Completer<void>();

        final start = controller.startRecord();
        await _until(
          () => ble.deviceInfoWrites >= 1,
          reason: 'start probe wrote device info request',
        );
        final begin = controller.beginWifiExport();
        await _until(
          () => wifi.openCalls == 1,
          reason: 'export preparation entered during probe',
        );

        ble.emitDeviceInfo(false);
        final started = await start.timeout(const Duration(seconds: 2));
        expect(
          started,
          isFalse,
          reason: 'export owns the link; the probe window must abort',
        );
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));
        expect(controller.statusMessage, contains('导出'));
        expect(controller.errorMessage, isNot(contains('设备已在录音')));
        expect(controller.errorMessage, isNot(contains('无法确认设备空闲')));

        wifi.openGate!.complete();
        wifi.openGate = null;
        await begin.timeout(const Duration(seconds: 2));
        await controller.cancelWifiExport().timeout(const Duration(seconds: 2));
      },
    );

    test(
      'export start during the preparing journal flush aborts with export copy and never sends start',
      () async {
        final ble = _ControllerBle()
          ..autoRespondDeviceInfo = true
          ..deviceInfoRecording = false;
        final wifi = _TestWifi()..callOnConfigured = false;
        addTearDown(ble.dispose);
        addTearDown(wifi.forceClose);
        addTearDown(wifi.close);
        final journalDir = _tempDir('wifi_asr_ui_take_');
        final store = _GatedTakeIdentityStore(
          file: File(p.join(journalDir.path, 'take_identity.json')),
        );
        addTearDown(store.close);
        final controller = makeController(
          ble: ble,
          wifi: wifi,
          takeIdentityStore: store,
        );
        controller.files = <OfflineFileEntry>[
          OfflineFileEntry(fileId: 1700002006, sizeBytes: 20),
        ];
        wifi.openGate = Completer<void>();

        final start = controller.startRecord();
        await store.flushReached.future.timeout(const Duration(seconds: 2));
        final begin = controller.beginWifiExport();
        await _until(
          () => wifi.openCalls == 1,
          reason: 'export preparation entered during journal flush',
        );
        store.flushGate.complete();

        final started = await start.timeout(const Duration(seconds: 2));
        expect(
          started,
          isFalse,
          reason: 'export owns the link; the journal window must abort',
        );
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, contains('正在导出录音'));
        expect(controller.statusMessage, contains('导出'));
        expect(controller.errorMessage, isNot(contains('设备已在录音')));
        expect(controller.errorMessage, isNot(contains('无法确认设备空闲')));

        wifi.openGate!.complete();
        wifi.openGate = null;
        await begin.timeout(const Duration(seconds: 2));
        await controller.cancelWifiExport().timeout(const Duration(seconds: 2));
      },
    );

    test(
      'device busy probe refusal keeps the existing copy without an export',
      () async {
        final ble = _ControllerBle()
          ..autoRespondDeviceInfo = true
          ..deviceInfoRecording = true;
        final wifi = _TestWifi();
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        final controller = makeController(ble: ble, wifi: wifi);

        final started = await controller
            .startRecord()
            .timeout(const Duration(seconds: 2));

        expect(started, isFalse);
        expect(ble.startRecordWrites, isEmpty);
        expect(controller.errorMessage, '设备已在录音，请先在设备上结束当前录音');
        expect(controller.statusMessage, '设备已在录音');
      },
    );
  });

  group('recording detail scopes unknown take state to the current take', () {
    Future<void> pumpDetail(
      WidgetTester tester,
      _DetailController controller,
      RecordingDetailScreen screen, {
      Size size = const Size(390, 844),
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: MaterialApp(theme: AppTheme.light, home: screen),
        ),
      );
      await tester.pumpAndSettle();
    }

    Finder menuItem(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate(
        (widget) => widget is PopupMenuItem<String>,
      ),
    );

    bool menuEnabled(WidgetTester tester, String label) => tester
        .widget<PopupMenuItem<String>>(menuItem(label))
        .enabled;

    FocusNode detailFocus(WidgetTester tester, RecordingReference ref) =>
        Focus.of(
          tester.element(
            find.byKey(ValueKey('recording-detail-${ref.key}')),
          ),
        );

    testWidgets(
      'unrelated historical recording stays playable, deletable and keyboard-controllable while another take is uncertain',
      (tester) async {
        const currentRef = RecordingReference(
          sessionId: 'live-A',
          fileId: 123,
          path: '/tmp/a/123.opus',
        );
        const historyRef = RecordingReference(
          fileId: 456,
          path: '/tmp/b/456.opus',
        );
        final c = _DetailController()
          ..currentReference = currentRef
          ..unknownTake = true;
        c.views[historyRef.key] = const RecordingViewData(
          reference: historyRef,
          path: '/tmp/b/456.opus',
          title: '历史访谈',
          text: '历史文字稿',
        );
        c.localDurations['/tmp/b/456.opus'] = const Duration(
          minutes: 2,
          seconds: 5,
        );
        addTearDown(c.dispose);

        await pumpDetail(tester, c, RecordingDetailScreen(reference: historyRef));

        expect(find.text('录音状态待确认'), findsNothing);
        expect(find.text('录音状态确认后即可播放'), findsNothing);
        expect(find.byType(InlinePlayer), findsOneWidget);
        expect(find.textContaining('02:05'), findsWidgets);

        await tester.tap(find.byTooltip('更多操作'));
        await tester.pumpAndSettle();
        expect(menuEnabled(tester, '删除…'), isTrue);
        await tester.tapAt(const Offset(8, 8));
        await tester.pumpAndSettle();

        detailFocus(tester, historyRef).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(c.playCalls, const <String>['/tmp/b/456.opus']);

        c
          ..playingPath = '/tmp/b/456.opus'
          ..isPlaying = true
          ..position = const Duration(seconds: 10)
          ..duration = const Duration(seconds: 60)
          ..notifyListeners();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(c.seeks, const <Duration>[
          Duration(seconds: -5),
          Duration(seconds: 5),
        ]);

        final current = _DetailController()
          ..currentReference = currentRef
          ..unknownTake = true;
        current.views[currentRef.key] = const RecordingViewData(
          reference: currentRef,
          path: '/tmp/a/123.opus',
          title: '当前录音',
          text: '',
        );
        addTearDown(current.dispose);
        await pumpDetail(
          tester,
          current,
          RecordingDetailScreen(reference: currentRef),
        );

        expect(find.text('录音状态待确认'), findsWidgets);
        expect(find.text('录音状态确认后即可播放'), findsOneWidget);
        expect(find.byType(InlinePlayer), findsNothing);
        await tester.tap(find.byTooltip('更多操作'));
        await tester.pumpAndSettle();
        expect(menuEnabled(tester, '删除…'), isFalse);
        await tester.tapAt(const Offset(8, 8));
        await tester.pumpAndSettle();
        detailFocus(tester, currentRef).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(current.playCalls, isEmpty);
      },
    );

    testWidgets(
      'unknown take state follows session, then path, then file id fallback',
      (tester) async {
        final cases = <
          ({
            String label,
            RecordingReference? current,
            RecordingReference reference,
            bool pending,
          })
        >[
          (
            label: 'same session, different file and path',
            current: const RecordingReference(
              sessionId: 's-1',
              fileId: 123,
              path: '/tmp/one.opus',
            ),
            reference: const RecordingReference(
              sessionId: 's-1',
              fileId: 999,
              path: '/tmp/other.opus',
            ),
            pending: true,
          ),
          (
            label: 'different session, same file id and path',
            current: const RecordingReference(
              sessionId: 's-a',
              fileId: 123,
              path: '/tmp/a.opus',
            ),
            reference: const RecordingReference(
              sessionId: 's-b',
              fileId: 123,
              path: '/tmp/a.opus',
            ),
            pending: false,
          ),
          (
            label: 'no session on reference, both paths known and different',
            current: const RecordingReference(
              sessionId: 's-a',
              fileId: 123,
              path: '/tmp/a.opus',
            ),
            reference: const RecordingReference(
              fileId: 123,
              path: '/tmp/b.opus',
            ),
            pending: false,
          ),
          (
            label: 'no session on reference, same path and different file id',
            current: const RecordingReference(
              sessionId: 's-a',
              fileId: 123,
              path: '/tmp/a.opus',
            ),
            reference: const RecordingReference(
              fileId: 777,
              path: '/tmp/a.opus',
            ),
            pending: true,
          ),
          (
            label: 'both sides lack a path and file id matches',
            current: const RecordingReference(sessionId: 's-a', fileId: 123),
            reference: const RecordingReference(fileId: 123),
            pending: true,
          ),
          (
            label: 'no current reference',
            current: null,
            reference: const RecordingReference(
              fileId: 456,
              path: '/tmp/history.opus',
            ),
            pending: false,
          ),
        ];

        for (final item in cases) {
          final c = _DetailController()
            ..currentReference = item.current
            ..unknownTake = true;
          c.views[item.reference.key] = RecordingViewData(
            reference: item.reference,
            path: item.reference.path,
            title: item.label,
            text: item.pending ? '' : '文字稿',
          );
          if (item.reference.path != null) {
            c.localDurations[item.reference.path!] = const Duration(
              minutes: 1,
              seconds: 5,
            );
          }
          addTearDown(c.dispose);
          await pumpDetail(
            tester,
            c,
            RecordingDetailScreen(reference: item.reference),
          );
          if (item.pending) {
            expect(
              find.text('录音状态待确认'),
              findsWidgets,
              reason: '${item.label}: expected pending state',
            );
            expect(find.text('录音状态确认后即可播放'), findsOneWidget);
            expect(find.byType(InlinePlayer), findsNothing);
          } else {
            expect(
              find.text('录音状态待确认'),
              findsNothing,
              reason: '${item.label}: unrelated recording must stay ready',
            );
            expect(find.text('录音状态确认后即可播放'), findsNothing);
            expect(find.byType(InlinePlayer), findsOneWidget);
            expect(
              find.textContaining('01:05'),
              findsWidgets,
              reason: '${item.label}: duration stays visible',
            );
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
    );

    testWidgets(
      'list page keeps non-selecting state empty and scopes row status without scanning hidden rows',
      (tester) async {
        const currentRef = RecordingReference(
          sessionId: 'live-A',
          fileId: 123,
          path: '/tmp/a/123.opus',
        );
        const rowCount = 80;
        final paths = <String>[
          for (var i = 0; i < rowCount; i++)
            '/tmp/b/${1079 - i}.opus',
        ];
        final historyPath = paths.first;
        final hiddenTailPath = paths.last;
        final historyRef = RecordingReference(
          fileId: 1079,
          path: historyPath,
        );
        final c = _DetailController()
          ..connected = true
          ..currentReference = currentRef
          ..unknownTake = false
          ..exportedPaths = paths;
        c.views[historyRef.key] = RecordingViewData(
          reference: historyRef,
          path: historyPath,
          title: '历史访谈',
          text: '历史文字稿',
        );
        addTearDown(c.dispose);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: c,
            child: MaterialApp(
              theme: AppTheme.light,
              home: const Scaffold(body: FilesBody()),
            ),
          ),
        );
        await tester.pump();

        final rowFinder = find.byKey(ValueKey('recording-row-$historyPath'));
        final hiddenTailFinder = find.byKey(
          ValueKey('recording-row-$hiddenTailPath'),
        );
        expect(rowFinder, findsOneWidget);
        expect(
          hiddenTailFinder,
          findsNothing,
          reason: 'the tail row must stay off-screen for the scan check',
        );
        expect(
          find.byKey(const ValueKey('recording-selection-toolbar')),
          findsNothing,
        );
        expect(find.byType(Checkbox), findsNothing);
        expect(c.selecting, isFalse);
        expect(c.selectedFileIds, isEmpty);
        expect(
          c.recordingViewCalls,
          greaterThan(0),
          reason: 'visible rows still resolve their display data',
        );
        expect(
          c.recordingViewCalls,
          lessThan(rowCount),
          reason: 'non-selecting rendering must never resolve every row',
        );
        final baselineCalls = c.recordingViewCalls;
        final baselinePaths = Set<String?>.of(c.viewedPaths);
        expect(baselinePaths, isNot(contains(hiddenTailPath)));

        c
          ..unknownTake = true
          ..recordingViewCalls = 0
          ..viewedPaths.clear()
          ..notifyListeners();
        await tester.pump();

        expect(
          c.recordingViewCalls,
          baselineCalls,
          reason: 'unknown-take scoping must touch only the same visible rows',
        );
        expect(
          c.viewedPaths,
          baselinePaths,
          reason: 'no hidden tail path may enter the selection-style scan',
        );
        expect(c.viewedPaths, isNot(contains(hiddenTailPath)));
        expect(c.selecting, isFalse);
        expect(c.selectedFileIds, isEmpty);
        expect(
          find.byKey(const ValueKey('recording-selection-toolbar')),
          findsNothing,
        );
        expect(find.byType(Checkbox), findsNothing);
        expect(
          find.descendant(
            of: rowFinder,
            matching: find.textContaining('录音状态待确认'),
          ),
          findsNothing,
          reason: 'an unrelated historical row must not inherit pending state',
        );
        expect(hiddenTailFinder, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('ASR settings save and enable serialization', () {
    test(
      'a pending applySettings save serializes a following setEnabled(false)',
      () async {
        final dir = _tempDir('wifi_asr_ui_save_a_');
        final file = File(p.join(dir.path, 'asr_settings.json'));
        final store = _SettingsFile(file);
        await store.write(
          const AsrSettings(
            enabled: true,
            baseUrl: 'http://old.example',
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final saver = _GatedSettingsSaver(store);
        final logs = <String>[];
        final service = AsrService.forTesting(
          settingsLoader: store.load,
          settingsSaver: saver.call,
          secretStore: RecordingSecretStore(),
          logSink: logs.add,
        );
        addTearDown(service.dispose);
        await service.loadSettings();

        saver.gate = Completer<void>();
        saver.gateNext = true;
        saver.entered = Completer<void>();
        addTearDown(() async {
          final gate = saver.gate;
          if (gate != null && !gate.isCompleted) {
            gate.complete();
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        });
        final apply = service.applySettings(
          const AsrSettings(
            enabled: true,
            baseUrl: 'http://new.example',
            model: 'new-model',
            mode: AsrMode.batch,
          ),
        );
        await saver.entered!.future.timeout(const Duration(seconds: 2));

        final toggle = service.setEnabled(false);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          saver.overlapped,
          isFalse,
          reason: 'setEnabled must wait behind the in-flight save transaction',
        );
        expect(saver.saved, hasLength(1));

        saver.gate!.complete();
        saver.gate = null;
        final result = await apply.timeout(const Duration(seconds: 3));
        await toggle.timeout(const Duration(seconds: 3));

        expect(result.ok, isTrue);
        expect(service.settings.enabled, isFalse);
        expect(service.settings.baseUrl, 'http://new.example');
        expect(service.settings.model, 'new-model');
        final disk = await store.read();
        expect(disk.enabled, isFalse);
        expect(disk.baseUrl, 'http://new.example');
        expect(disk.model, 'new-model');
        expect(saver.saved, hasLength(2));
        expect(saver.saved.last.enabled, isFalse);
        expect(logs.join('\n'), isNot(contains('failed')));
      },
    );

    test(
      'setEnabled(true) followed by an older apply candidate preserves the newest toggle intent',
      () async {
        final dir = _tempDir('wifi_asr_ui_save_b_');
        final file = File(p.join(dir.path, 'asr_settings.json'));
        final store = _SettingsFile(file);
        await store.write(
          const AsrSettings(
            enabled: false,
            baseUrl: 'http://old.example',
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final saver = _GatedSettingsSaver(store);
        final logs = <String>[];
        final service = AsrService.forTesting(
          settingsLoader: store.load,
          settingsSaver: saver.call,
          secretStore: RecordingSecretStore(),
          logSink: logs.add,
        );
        addTearDown(service.dispose);
        await service.loadSettings();

        saver.gate = Completer<void>();
        saver.gateNext = true;
        saver.entered = Completer<void>();
        addTearDown(() async {
          final gate = saver.gate;
          if (gate != null && !gate.isCompleted) {
            gate.complete();
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        });
        final enable = service.setEnabled(true);
        await saver.entered!.future.timeout(const Duration(seconds: 2));

        final applied = service.applySettings(
          const AsrSettings(
            enabled: false,
            baseUrl: 'http://new.example',
            model: 'new-model',
            mode: AsrMode.batch,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          saver.overlapped,
          isFalse,
          reason: 'applySettings must queue behind the enable write',
        );
        expect(saver.saved, hasLength(1));

        saver.gate!.complete();
        saver.gate = null;
        await enable.timeout(const Duration(seconds: 3));
        final result = await applied.timeout(const Duration(seconds: 3));

        expect(result.ok, isTrue);
        expect(
          result.settings.enabled,
          isTrue,
          reason: 'the newest toggle intent wins over a stale candidate',
        );
        expect(result.settings.baseUrl, 'http://new.example');
        expect(result.settings.model, 'new-model');
        expect(service.settings.enabled, isTrue);
        expect(service.settings.baseUrl, 'http://new.example');
        expect(service.settings.model, 'new-model');
        var disk = await store.read();
        expect(disk.enabled, isTrue);
        expect(disk.baseUrl, 'http://new.example');
        expect(disk.model, 'new-model');
        expect(logs.join('\n'), isNot(contains('failed')));

        await service.setEnabled(false).timeout(const Duration(seconds: 3));
        expect(service.settings.enabled, isFalse);
        disk = await store.read();
        expect(disk.enabled, isFalse);
        expect(disk.baseUrl, 'http://new.example');
        expect(disk.model, 'new-model');
      },
    );

    test(
      'a failed enable save rolls back and a repeated enable becomes a no-op',
      () async {
        final dir = _tempDir('wifi_asr_ui_save_c_');
        final file = File(p.join(dir.path, 'asr_settings.json'));
        final store = _SettingsFile(file);
        await store.write(
          const AsrSettings(
            enabled: false,
            baseUrl: 'http://old.example',
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final saver = _GatedSettingsSaver(store);
        final logs = <String>[];
        final service = AsrService.forTesting(
          settingsLoader: store.load,
          settingsSaver: saver.call,
          secretStore: RecordingSecretStore(),
          logSink: logs.add,
        );
        addTearDown(service.dispose);
        await service.loadSettings();

        saver.failNext = StateError('disk full');
        await service.setEnabled(true).timeout(const Duration(seconds: 3));
        expect(
          service.settings.enabled,
          isFalse,
          reason: 'a failed saver must roll back the runtime switch',
        );
        expect((await store.read()).enabled, isFalse);
        expect(saver.saved, hasLength(1));

        await service.setEnabled(true).timeout(const Duration(seconds: 3));
        expect(service.settings.enabled, isTrue);
        var disk = await store.read();
        expect(disk.enabled, isTrue);
        expect(disk.baseUrl, 'http://old.example');
        final callsAfterEnable = saver.saved.length;

        await service.setEnabled(true).timeout(const Duration(seconds: 3));
        expect(
          saver.saved.length,
          callsAfterEnable,
          reason: 'enabling an already enabled switch must not write again',
        );
        disk = await store.read();
        expect(disk.enabled, isTrue);
      },
    );

    test(
      'enabling without a configured address stays off and writes nothing',
      () async {
        final dir = _tempDir('wifi_asr_ui_save_d_');
        final file = File(p.join(dir.path, 'asr_settings.json'));
        final store = _SettingsFile(file);
        await store.write(const AsrSettings());
        final saver = _GatedSettingsSaver(store);
        final service = AsrService.forTesting(
          settingsLoader: store.load,
          settingsSaver: saver.call,
          secretStore: RecordingSecretStore(),
          logSink: (_) {},
        );
        addTearDown(service.dispose);
        await service.loadSettings();

        await service.setEnabled(true).timeout(const Duration(seconds: 3));

        expect(service.settings.enabled, isFalse);
        expect(saver.saved, isEmpty);
      },
    );

    test(
      'controller save keeps the live enabled state instead of a stale disabled candidate',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final dir = _tempDir('wifi_asr_ui_save_e_');
        final file = File(p.join(dir.path, 'asr_settings.json'));
        final store = _SettingsFile(file);
        await store.write(
          AsrSettings(
            enabled: false,
            baseUrl: server.baseUrl,
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final saver = _GatedSettingsSaver(store);
        final service = AsrService.forTesting(
          settingsLoader: store.load,
          settingsSaver: saver.call,
          secretStore: RecordingSecretStore(),
          logSink: (_) {},
        );
        addTearDown(service.dispose);
        final ble = _ControllerBle();
        final wifi = _TestWifi();
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        final controller = _ExportController(
          ble: ble,
          wifi: wifi,
          asrService: service,
        );
        addTearDown(controller.dispose);

        await controller.setAsrEnabled(true).timeout(const Duration(seconds: 5));
        await _until(
          () => controller.asrEnabled && service.settings.enabled,
          reason: 'service enabled through controller',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect((await store.read()).enabled, isTrue);

        final result = await controller
            .saveAsrSettings(
              AsrSettings(
                enabled: false,
                baseUrl: server.baseUrl,
                model: 'new-model',
                mode: AsrMode.batch,
              ),
            )
            .timeout(const Duration(seconds: 5));

        expect(result.ok, isTrue);
        expect(
          controller.asrEnabled,
          isTrue,
          reason: 'a stale disabled candidate must not disable the live switch',
        );
        expect(service.settings.enabled, isTrue);
        expect(service.settings.model, 'new-model');
        final disk = await store.read();
        expect(disk.enabled, isTrue);
        expect(disk.model, 'new-model');
        expect(disk.baseUrl, server.baseUrl);
        await service.stop();
      },
    );

    test(
      'controller serializes a save with a toggle pressed while it is in flight',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final dir = _tempDir('wifi_asr_ui_save_f_');
        final file = File(p.join(dir.path, 'asr_settings.json'));
        final store = _SettingsFile(file);
        await store.write(
          AsrSettings(
            enabled: false,
            baseUrl: server.baseUrl,
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final saver = _GatedSettingsSaver(store);
        final service = AsrService.forTesting(
          settingsLoader: store.load,
          settingsSaver: saver.call,
          secretStore: RecordingSecretStore(),
          logSink: (_) {},
        );
        addTearDown(service.dispose);
        final ble = _ControllerBle();
        final wifi = _TestWifi();
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        final controller = _ExportController(
          ble: ble,
          wifi: wifi,
          asrService: service,
        );
        addTearDown(controller.dispose);

        await controller.setAsrEnabled(true).timeout(const Duration(seconds: 5));
        await _until(
          () => controller.asrEnabled && service.settings.enabled,
          reason: 'service enabled through controller',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect((await store.read()).enabled, isTrue);

        saver.gate = Completer<void>();
        saver.gateNext = true;
        saver.entered = Completer<void>();
        addTearDown(() async {
          final gate = saver.gate;
          if (gate != null && !gate.isCompleted) {
            gate.complete();
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        });
        final save = controller.saveAsrSettings(
          AsrSettings(
            enabled: true,
            baseUrl: server.baseUrl,
            model: 'new-model',
            mode: AsrMode.batch,
          ),
        );
        await saver.entered!.future.timeout(const Duration(seconds: 2));

        final toggle = controller.setAsrEnabled(false);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          saver.overlapped,
          isFalse,
          reason: 'controller must serialize save and toggle actions',
        );

        saver.gate!.complete();
        saver.gate = null;
        final result = await save.timeout(const Duration(seconds: 5));
        await toggle.timeout(const Duration(seconds: 5));

        expect(result.ok, isTrue);
        expect(controller.asrEnabled, isFalse);
        expect(
          service.settings.enabled,
          isFalse,
          reason: 'runtime settings must match the final toggle',
        );
        expect(service.settings.model, 'new-model');
        expect(service.settings.baseUrl, server.baseUrl);
        final disk = await store.read();
        expect(disk.enabled, isFalse);
        expect(disk.model, 'new-model');
        expect(disk.baseUrl, server.baseUrl);
        expect(saver.overlapped, isFalse);
        await service.stop();
      },
    );
    test(
      'controller holds a toggle until its own save finishes even without a service FIFO',
      () async {
        final service = _ControllableAsrService(
          const AsrSettings(
            enabled: true,
            baseUrl: 'https://old.example/v1',
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final ble = _ControllerBle();
        final wifi = _TestWifi();
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        addTearDown(service.dispose);
        final controller = _ExportController(
          ble: ble,
          wifi: wifi,
          asrService: service,
        )..connected = true
          ..bound = true
          ..phase = AppPhase.ready
          ..asrEnabled = true;
        addTearDown(controller.dispose);
        final applyGate = Completer<void>();
        final applyEntered = Completer<void>();
        service
          ..gateApplyNext = true
          ..applyGate = applyGate
          ..applyEntered = applyEntered;
        addTearDown(() {
          if (!applyGate.isCompleted) applyGate.complete();
        });

        final save = controller.saveAsrSettings(
          const AsrSettings(
            enabled: true,
            baseUrl: 'https://new.example/v1',
            model: 'new-model',
            mode: AsrMode.batch,
          ),
        );
        await applyEntered.future.timeout(const Duration(seconds: 2));
        expect(service.calls, const <String>['apply:start']);

        final toggle = controller.setAsrEnabled(false);
        await pumpEventQueue(times: 30);
        expect(
          service.setEnabledCalls,
          isEmpty,
          reason:
              'the controller must not call the service toggle while its save is pending',
        );
        expect(service.calls, const <String>['apply:start']);
        expect(controller.asrEnabled, isTrue);
        expect(service.overlapped, isFalse);

        applyGate.complete();
        final result = await save.timeout(const Duration(seconds: 2));
        await toggle.timeout(const Duration(seconds: 2));

        expect(result.ok, isTrue, reason: result.message);
        expect(controller.asrEnabled, isFalse);
        expect(service.settings.enabled, isFalse);
        expect(service.settings.baseUrl, 'https://new.example/v1');
        expect(service.settings.model, 'new-model');
        expect(service.setEnabledCalls, const <bool>[false]);
        expect(service.calls, const <String>[
          'apply:start',
          'apply:end',
          'setEnabled:start:off',
          'setEnabled:end:off',
          'stop',
        ]);
        expect(service.overlapped, isFalse);
      },
    );

    test(
      'controller holds a stale save behind a toggle and passes the live switch state',
      () async {
        final service = _ControllableAsrService(
          const AsrSettings(
            enabled: false,
            baseUrl: 'https://old.example/v1',
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final ble = _ControllerBle();
        final wifi = _TestWifi();
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        addTearDown(service.dispose);
        final controller = _ExportController(
          ble: ble,
          wifi: wifi,
          asrService: service,
        )..connected = true
          ..bound = true
          ..phase = AppPhase.ready;
        addTearDown(controller.dispose);
        final enabledGate = Completer<void>();
        final enabledEntered = Completer<void>();
        service
          ..gateEnabledNext = true
          ..enabledGate = enabledGate
          ..enabledEntered = enabledEntered;
        addTearDown(() {
          if (!enabledGate.isCompleted) enabledGate.complete();
        });

        final toggle = controller.setAsrEnabled(true);
        await enabledEntered.future.timeout(const Duration(seconds: 2));
        expect(service.probeCalls, 1);
        expect(service.setEnabledCalls, const <bool>[true]);
        expect(controller.asrEnabled, isFalse);

        final save = controller.saveAsrSettings(
          const AsrSettings(
            enabled: false,
            baseUrl: 'https://new.example/v1',
            model: 'new-model',
            mode: AsrMode.batch,
          ),
        );
        await pumpEventQueue(times: 30);
        expect(
          service.applyCandidates,
          isEmpty,
          reason:
              'the controller must not call applySettings before the queued toggle finishes',
        );
        expect(service.overlapped, isFalse);
        expect(controller.asrEnabled, isFalse);

        enabledGate.complete();
        await toggle.timeout(const Duration(seconds: 2));
        final result = await save.timeout(const Duration(seconds: 2));

        expect(result.ok, isTrue, reason: result.message);
        expect(service.applyCandidates, hasLength(1));
        expect(
          service.applyCandidates.single.enabled,
          isTrue,
          reason:
              'the save candidate must inherit the live controller switch state',
        );
        expect(service.applyCandidates.single.baseUrl, 'https://new.example/v1');
        expect(service.applyCandidates.single.model, 'new-model');
        expect(controller.asrEnabled, isTrue);
        expect(service.settings.enabled, isTrue);
        expect(service.settings.baseUrl, 'https://new.example/v1');
        expect(service.settings.model, 'new-model');
        expect(service.calls, const <String>[
          'probe',
          'setEnabled:start:on',
          'setEnabled:end:on',
          'start',
          'apply:start',
          'apply:end',
        ]);
        expect(service.overlapped, isFalse);
      },
    );
    testWidgets(
      'toggling the ASR switch during an in-flight save keeps runtime, service and stored settings consistent',
      (tester) async {
        final disk = _MemoryAsrDisk(
          const AsrSettings(
            enabled: false,
            baseUrl: 'https://old.example/v1',
            apiKeyRef: AsrSettings.apiKeyRefMemory,
            model: 'old-model',
            mode: AsrMode.batch,
          ),
        );
        final gate = Completer<void>();
        disk.gates[1] = gate;
        final service = AsrService.forTesting(
          settingsLoader: disk.load,
          settingsSaver: disk.save,
          secretStore: RecordingSecretStore(initial: 'sk-test-123456'),
          saveJournal: const _MemorySecretSaveJournal(),
          pcmPort: 0,
          logSink: (_) {},
        );
        final ble = _ControllerBle();
        final wifi = _TestWifi();
        final controller = _ExportController(
          ble: ble,
          wifi: wifi,
          asrService: service,
        )..connected = true
          ..bound = true
          ..phase = AppPhase.ready
          ..asrEnabled = true;
        addTearDown(ble.dispose);
        addTearDown(wifi.close);
        addTearDown(service.dispose);
        addTearDown(controller.dispose);
        addTearDown(disk.releaseAll);
        await service.loadSettings();

        tester.view.physicalSize = const Size(720, 3200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: SettingsScreen(key: UniqueKey()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        const groupKey = ValueKey('settings-asr-group');
        const urlKey = ValueKey('settings-asr-base-url');
        const modelKey = ValueKey('settings-asr-model');
        const saveKey = ValueKey('settings-asr-save');
        Finder field(Key key) => find.descendant(
          of: find.byKey(key),
          matching: find.byType(TextField),
        );

        await tester.ensureVisible(field(urlKey));
        await tester.pump();
        await tester.enterText(field(urlKey), 'https://ui-new.example/v1');
        await tester.enterText(field(modelKey), 'ui-new-model');
        await tester.pump();
        await tester.ensureVisible(find.byKey(saveKey));
        await tester.pump();
        await tester.tap(find.byKey(saveKey));
        for (var i = 0; i < 50 && disk.started == 0; i++) {
          await tester.pump();
        }
        expect(
          disk.started,
          1,
          reason: 'the settings save must reach the gated settings store',
        );

        final switchFinder = find.descendant(
          of: find.byKey(groupKey),
          matching: find.byType(Switch),
        );
        expect(switchFinder, findsOneWidget);
        await tester.ensureVisible(switchFinder);
        await tester.pump();
        expect(
          tester.widget<Switch>(switchFinder).onChanged,
          isNotNull,
          reason: 'the switch stays interactive while a save is in flight',
        );
        await tester.tap(switchFinder);
        await tester.pump();
        expect(
          controller.asrEnabled,
          isTrue,
          reason: 'the queued toggle must wait for the in-flight save',
        );
        expect(
          disk.started,
          1,
          reason: 'the toggle must not start a second settings write while the save is pending',
        );
        expect(disk.active, 1);
        expect(disk.maxActive, 1);

        gate.complete();
        for (var i = 0; i < 400; i++) {
          await tester.pump(const Duration(milliseconds: 5));
          if (disk.started >= 2 &&
              disk.active == 0 &&
              !controller.asrEnabled) {
            break;
          }
        }

        expect(disk.active, 0);
        expect(disk.started, greaterThanOrEqualTo(2));
        expect(controller.asrEnabled, isFalse);
        expect(service.settings.enabled, isFalse);
        expect(service.settings.baseUrl, 'https://ui-new.example/v1');
        expect(service.settings.model, 'ui-new-model');
        expect(disk.stored.enabled, isFalse);
        expect(disk.stored.baseUrl, 'https://ui-new.example/v1');
        expect(disk.stored.model, 'ui-new-model');
        expect(disk.saved, hasLength(2));
        expect(disk.saved.first.enabled, isTrue);
        expect(disk.saved.first.baseUrl, 'https://ui-new.example/v1');
        expect(disk.saved.first.model, 'ui-new-model');
        expect(disk.saved.last.enabled, isFalse);
        expect(disk.saved.last.baseUrl, 'https://ui-new.example/v1');
        expect(disk.saved.last.model, 'ui-new-model');
        expect(disk.maxActive, 1, reason: 'settings writes must not overlap');
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('ASR settings form validation', () {
    Future<List<String>> snackTexts(WidgetTester tester) async {
      return tester
          .widgetList<Text>(
            find.descendant(
              of: find.byType(SnackBar),
              matching: find.byType(Text),
            ),
          )
          .map((text) => text.data ?? '')
          .toList();
    }

    testWidgets(
      'invalid API keys are rejected in the form before save or test upload',
      (tester) async {
        final controller = _AsrUiController();
        addTearDown(controller.dispose);
        tester.view.physicalSize = const Size(720, 3200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: SettingsScreen(key: UniqueKey()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        const groupKey = ValueKey('settings-asr-group');
        const keyFieldKey = ValueKey('settings-asr-api-key');
        const chunkFieldKey = ValueKey('settings-asr-chunk-seconds');
        const saveKey = ValueKey('settings-asr-save');
        const testKey = ValueKey('settings-asr-test');
        await tester.scrollUntilVisible(
          find.byKey(groupKey),
          400,
          scrollable: find.byType(Scrollable).first,
          maxScrolls: 80,
        );
        await tester.pump();
        await tester.pump();

        Finder field(Key key) => find.descendant(
          of: find.byKey(key),
          matching: find.byType(TextField),
        );
        String? errorOf(Key key) =>
            tester.widget<TextField>(field(key)).decoration?.errorText;

        Future<void> enter(Key key, String text) async {
          await tester.ensureVisible(field(key));
          await tester.pump();
          await tester.enterText(field(key), text);
          await tester.pump();
        }

        Future<void> tapAction(Key key) async {
          await tester.ensureVisible(find.byKey(key));
          await tester.pump();
          await tester.tap(find.byKey(key));
          await tester.pump();
          await tester.pump();
        }

        for (final entry in <({String key, String marker})>[
          (key: 'LEAKUI-A KEY', marker: 'LEAKUI-A'),
          (key: 'LEAKUI-B\nKEY', marker: 'LEAKUI-B'),
        ]) {
          await enter(keyFieldKey, entry.key);
          await tapAction(saveKey);
          expect(controller.saveCalls, 0);
          expect(
            errorOf(keyFieldKey),
            isNotNull,
            reason: '${entry.marker}: API Key field shows an error',
          );
          final fieldError = errorOf(keyFieldKey)!;
          expect(fieldError, isNot(contains(entry.marker)));
          expect(
            fieldError,
            anyOf(contains('API Key'), contains('字符'), contains('格式')),
          );
          final snacks = await snackTexts(tester);
          expect(
            snacks.any((text) => text.contains('未保存：')),
            isTrue,
            reason: 'save must be blocked with the existing not-saved notice',
          );
          expect(snacks.any((text) => text.contains(entry.marker)), isFalse);
        }

        await enter(keyFieldKey, 'LEAKUI-C KEY');
        await tapAction(testKey);
        expect(controller.testCalls, 0);
        expect(errorOf(keyFieldKey), isNotNull);
        final testSnacks = await snackTexts(tester);
        expect(
          testSnacks.any((text) => text.contains('未实测：')),
          isTrue,
          reason: 'test upload must be blocked before uploading',
        );
        expect(testSnacks.any((text) => text.contains('LEAKUI-C')), isFalse);

        await enter(keyFieldKey, 'sk-valid-key');
        await tapAction(saveKey);
        expect(
          controller.saveCalls,
          1,
          reason: 'a valid key passes form validation and reaches the controller',
        );
        expect(
          errorOf(keyFieldKey),
          isNull,
          reason: 'a valid key leaves no API Key field error',
        );

        await enter(chunkFieldKey, 'bad');
        await enter(keyFieldKey, 'LEAKUI-D KEY');
        await tapAction(saveKey);
        expect(controller.saveCalls, 1);
        expect(errorOf(chunkFieldKey), contains('批量分块'));
        expect(
          errorOf(keyFieldKey),
          isNull,
          reason: 'chunk validation runs before API key validation',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'the ASR toggle stays interactive while a save is in flight',
      (tester) async {
        final controller = _AsrUiController();
        addTearDown(controller.dispose);
        tester.view.physicalSize = const Size(720, 3200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: SettingsScreen(key: UniqueKey()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        const groupKey = ValueKey('settings-asr-group');
        const saveKey = ValueKey('settings-asr-save');
        await tester.scrollUntilVisible(
          find.byKey(groupKey),
          400,
          scrollable: find.byType(Scrollable).first,
          maxScrolls: 80,
        );
        await tester.pump();
        await tester.pump();

        final gate = Completer<AsrSettingsApplyResult>();
        controller.saveGate = gate;
        addTearDown(() {
          if (!gate.isCompleted) {
            gate.complete(
              AsrSettingsApplyResult(
                ok: true,
                message: '已保存。',
                settings: controller.settings,
              ),
            );
          }
        });
        await tester.ensureVisible(find.byKey(saveKey));
        await tester.pump();
        await tester.tap(find.byKey(saveKey));
        await tester.pump();
        expect(controller.saveCalls, 1);

        final switchFinder = find.descendant(
          of: find.byKey(groupKey),
          matching: find.byType(Switch),
        );
        await tester.ensureVisible(switchFinder);
        await tester.pump();
        final before = tester.widget<Switch>(switchFinder);
        expect(
          before.onChanged,
          isNotNull,
          reason: 'the switch stays clickable while a save is pending',
        );
        await tester.tap(switchFinder);
        await tester.pump();
        expect(controller.toggleValues, <bool>[false]);
        expect(controller.asrEnabled, isFalse);

        gate.complete(
          AsrSettingsApplyResult(
            ok: true,
            message: '已保存。',
            settings: controller.settings.copyWith(enabled: true),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
      },
    );
  });

}

class _NoopBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}
}

class _LocalAsr extends AsrService {
  _LocalAsr({
    super.settingsLoader,
    super.secretStore,
    super.httpClient,
  }) : super.forTesting(pcmPort: 0, logSink: _discardLog);

  static void _discardLog(String _) {}
}

/// Deterministic service seam whose save/toggle calls stay pending until the
/// test releases them, so controller-level queueing is observable on its own.
class _ControllableAsrService extends AsrService {
  _ControllableAsrService(AsrSettings initial)
      : _settingsValue = initial,
        super.forTesting(pcmPort: 0, logSink: _discardLog);

  static void _discardLog(String _) {}

  AsrSettings _settingsValue;
  bool _saveFailed = false;
  int activeOps = 0;
  bool overlapped = false;
  int probeCalls = 0;
  final List<String> calls = <String>[];
  final List<AsrSettings> applyCandidates = <AsrSettings>[];
  final List<bool> setEnabledCalls = <bool>[];
  bool gateApplyNext = false;
  Completer<void>? applyGate;
  Completer<void>? applyEntered;
  bool gateEnabledNext = false;
  Completer<void>? enabledGate;
  Completer<void>? enabledEntered;

  @override
  AsrSettings get settings => _settingsValue;

  @override
  bool get lastEnabledSaveFailed => _saveFailed;

  @override
  Future<AsrSettings> loadSettings() async => _settingsValue;

  @override
  Future<AsrAvailability> probe() async {
    probeCalls++;
    calls.add('probe');
    return const AsrAvailability.ok();
  }

  @override
  void start() {
    calls.add('start');
  }

  @override
  Future<void> stop({
    Duration grace = const Duration(milliseconds: 400),
  }) async {
    calls.add('stop');
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    final label = enabled ? 'on' : 'off';
    calls.add('setEnabled:start:$label');
    setEnabledCalls.add(enabled);
    activeOps++;
    if (activeOps > 1) overlapped = true;
    try {
      if (gateEnabledNext) {
        gateEnabledNext = false;
        final entered = enabledEntered;
        if (entered != null && !entered.isCompleted) entered.complete();
        final gate = enabledGate;
        if (gate != null) await gate.future;
      }
      _saveFailed = false;
      _settingsValue = _settingsValue.copyWith(
        enabled: enabled && _settingsValue.hasBaseUrl,
      );
    } finally {
      activeOps--;
      calls.add('setEnabled:end:$label');
    }
  }

  @override
  Future<AsrSettingsApplyResult> applySettings(
    AsrSettings candidate, {
    String? apiKey,
    bool clearKey = false,
  }) async {
    calls.add('apply:start');
    applyCandidates.add(candidate);
    activeOps++;
    if (activeOps > 1) overlapped = true;
    try {
      if (gateApplyNext) {
        gateApplyNext = false;
        final entered = applyEntered;
        if (entered != null && !entered.isCompleted) entered.complete();
        final gate = applyGate;
        if (gate != null) await gate.future;
      }
      _settingsValue = candidate.copyWith(
        enabled: candidate.enabled && candidate.hasBaseUrl,
      );
      return AsrSettingsApplyResult(
        ok: true,
        message: '已保存。',
        settings: _settingsValue,
      );
    } finally {
      activeOps--;
      calls.add('apply:end');
    }
  }
}

class _WifiBle {
  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);
  int openWrites = 0;
  int closeAttempts = 0;
  Completer<void>? gateCloses;

  Stream<DecodedPacket> get stream => _controller.stream;
  bool get hasListener => _controller.hasListener;

  Future<void> write(List<int> frame) async {
    if (frame.length < 7 || frame[5] != RxCmd.transportType) return;
    if (frame[6] == RxCmd.wifiConfigId) {
      openWrites++;
      return;
    }
    if (frame[6] == RxCmd.wifiCloseId) {
      closeAttempts++;
      final gate = gateCloses;
      if (gate != null) await gate.future;
    }
  }

  void emitWifiReady() {
    if (!_controller.isClosed) _controller.add(_wifiConfigReply());
  }

  Future<void> dispose() => _controller.close();
}

DecodedPacket _wifiConfigReply({bool success = true}) {
  final raw = Uint8List(17);
  final status = success ? 0x01 : 0x00;
  raw[4] = status;
  raw[5] = RxCmd.transportType;
  raw[6] = RxCmd.wifiConfigId;
  raw[9] = 1;
  raw[10] = 4;
  raw[11] = 168;
  raw[12] = 192;
  raw[13] = 4433 & 0xFF;
  raw[14] = (4433 >> 8) & 0xFF;
  return DecodedPacket(
    raw: raw,
    statusByte: status,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.wifiConfigId,
    payload: Uint8List(0),
  );
}

/// Accepts TCP/HTTP requests and never answers the WebSocket upgrade, keeping
/// an old transfer parked in its connect stage until it is cancelled.
class _StalledWsServer {
  _StalledWsServer._(this._server) {
    _server.listen((request) {
      requests++;
      _held.add(request);
    }, onError: (Object _) {});
  }

  static Future<_StalledWsServer> start() async =>
      _StalledWsServer._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final List<HttpRequest> _held = <HttpRequest>[];
  int requests = 0;

  int get port => _server.port;

  Future<void> close() => _server.close(force: true);
}

class _ControllerBle extends BleService {
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast();
  final StreamController<bool> _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  bool autoRespondDeviceInfo = false;
  bool? deviceInfoRecording = false;
  int deviceInfoWrites = 0;
  final List<List<int>> writes = <List<int>>[];
  final List<List<int>> startRecordWrites = <List<int>>[];
  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    writes.add(List<int>.unmodifiable(frame));
    if (frame.length < 7) return;
    if (listEquals(frame, DeviceCommands.startRecord())) {
      startRecordWrites.add(List<int>.unmodifiable(frame));
    }
    if (frame[5] == RxCmd.deviceInfoType && frame[6] == RxCmd.deviceInfoId) {
      deviceInfoWrites++;
      if (autoRespondDeviceInfo) {
        final recording = deviceInfoRecording ?? false;
        Timer.run(() {
          if (!_closed) emitDeviceInfo(recording);
        });
      }
    }
  }

  void emitDeviceInfo(bool recording) {
    if (_closed || _packets.isClosed) return;
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.deviceInfoType,
        cmdId: RxCmd.deviceInfoId,
        payload: Uint8List(0),
      ),
    );
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!_connection.isClosed) _connection.add(false);
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }
}

class _TestWifi extends WifiExportService {
  _TestWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final WifiEndpoint endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();

  WifiExportPlan? nextPlan;
  List<String> rawPaths = const <String>[];
  bool waitResult = true;
  bool emitProgress = true;
  bool callOnConfigured = false;
  Object? openError;
  Completer<void>? openGate;
  Completer<void>? _openCancel;
  Completer<void>? pendingBatchGate;
  Completer<void>? cancelGate;
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int transferFilesCalls = 0;
  int continuePendingBatchCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;
  List<int> lastTransferFileIds = const <int>[];

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  void forceClose() {
    final cancelOpen = _openCancel;
    if (cancelOpen != null && !cancelOpen.isCompleted) cancelOpen.complete();
    final gate = openGate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    final gate = pendingBatchGate;
    if (gate != null) await gate.future;
    return nextPlan;
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    openCalls++;
    if (emitProgress) {
      _progress.add(
        ExportProgress(
          phase: ExportPhase.openingSoftAp,
          message: '正在开启设备 SoftAP…',
          ssid: ssid ?? endpoint.ssid,
          password: password ?? endpoint.password,
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }
    final gate = openGate;
    if (gate != null) {
      final cancelSignal = _openCancel = Completer<void>();
      final released = await Future.any<bool>(<Future<bool>>[
        gate.future.then((_) => true),
        cancelSignal.future.then((_) => false),
      ]);
      if (identical(_openCancel, cancelSignal)) _openCancel = null;
      if (!released) {
        throw StateError('已取消 Wi-Fi 导出');
      }
    }
    final failure = openError;
    if (failure != null) throw failure;
    if (callOnConfigured && onConfigured != null) await onConfigured();
    if (emitProgress) {
      _progress.add(
        ExportProgress(
          phase: ExportPhase.awaitJoin,
          message: '设备热点启动中…',
          ssid: ssid ?? endpoint.ssid,
          password: password ?? endpoint.password,
          endpoint: endpoint,
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    transferFilesCalls++;
    lastTransferFileIds = <int>[for (final file in files) file.fileId];
    return rawPaths;
  }

  @override
  Future<List<String>> continuePendingBatch() async {
    continuePendingBatchCalls++;
    final plan = nextPlan;
    if (plan == null) return const <String>[];
    nextPlan = null;
    return rawPaths;
  }

  @override
  Future<void> discardPendingBatch() async {
    discardCalls++;
    nextPlan = null;
  }

  @override
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = WifiExportService.softApProbeInterval,
    Duration timeout = WifiExportService.softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async {
    waitCalls++;
    return waitResult;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    if (!_progress.isClosed) {
      _progress.add(
        ExportProgress(phase: ExportPhase.idle, message: '已取消导出'),
      );
    }
    final cancelOpen = _openCancel;
    if (cancelOpen != null && !cancelOpen.isCompleted) cancelOpen.complete();
    final gate = cancelGate;
    if (gate != null) await gate.future;
  }
}

class _ExportController extends RecorderController {
  _ExportController({
    required BleService ble,
    required WifiExportService wifi,
    super.asrService,
    super.takeIdentityStore,
  }) : super(
         loadPersistedState: false,
         ble: ble,
         wifi: wifi,
         audioProfileSink: (_) async {},
         persistedDeviceLoader: () async =>
             (bound: false, device: null, info: null),
         fileListQuietWindow: const Duration(milliseconds: 10),
         fileListPageTimeout: const Duration(milliseconds: 100),
         fileListRunTimeout: const Duration(milliseconds: 200),
       );

  int handshakeCalls = 0;
  Completer<void>? handshakeGate;
  bool handshakeResult = true;

  @override
  Future<bool> establishEncryptSession({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    handshakeCalls++;
    final gate = handshakeGate;
    if (gate != null) {
      phase = AppPhase.busy;
      statusMessage = '正在准备设备…';
      notifyListeners();
      await gate.future;
    }
    if (handshakeResult) {
      encryptReady = true;
      phase = AppPhase.ready;
      statusMessage = '设备已连接';
    } else {
      phase = AppPhase.ready;
      statusMessage = '连接设备失败';
    }
    notifyListeners();
    return handshakeResult;
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> stopScan() async {}
}

class _GatedTakeIdentityStore extends TakeIdentityStore {
  _GatedTakeIdentityStore({required File file})
    : super(enabled: true, debugFile: file);

  final Completer<void> flushReached = Completer<void>();
  final Completer<void> flushGate = Completer<void>();
  bool _gatedOnce = false;

  @override
  Future<void> flush() async {
    if (!_gatedOnce) {
      _gatedOnce = true;
      if (!flushReached.isCompleted) flushReached.complete();
      await flushGate.future;
    }
    return super.flush();
  }

  @override
  Future<void> close() async {
    if (!flushGate.isCompleted) flushGate.complete();
    await super.close();
  }
}

class _DetailController extends RecorderController {
  _DetailController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};
  int recordingViewCalls = 0;
  final Set<String?> viewedPaths = <String?>{};
  RecordingReference? currentReference;
  bool unknownTake = false;
  final Map<String, Duration?> localDurations = <String, Duration?>{};
  final List<String> playCalls = <String>[];
  final List<Duration> seeks = <Duration>[];
  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  @override
  RecordingReference? get currentRecordingReference => currentReference;

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  RecordingViewData recordingView(RecordingReference reference) {
    recordingViewCalls++;
    viewedPaths.add(reference.path);
    final view = views[reference.key];
    if (view != null) return view;
    return super.recordingView(reference);
  }

  @override
  Duration? localDurationForPath(String path) => localDurations[path];

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    if (playingPath == path) {
      isPlaying = !isPlaying;
    } else {
      playingPath = path;
      isPlaying = true;
      position = Duration.zero;
      duration = const Duration(minutes: 1);
    }
    notifyListeners();
  }

  @override
  Future<void> seekBy(Duration delta) async {
    seeks.add(delta);
  }

  @override
  bool get isLiveSession => recording;

  @override
  bool get canDownloadOverBle => false;

  @override
  BleDownloadProgress? get bleDownloadProgress => null;

  @override
  int? get activeBleDownloadFileId => null;

  @override
  bool get isExporting => false;

  @override
  bool get isWifiExportSession => false;

  @override
  bool get autoTransferActive => false;

  @override
  bool get asrConfigured => false;

  @override
  void dispose() {
    transcription.dispose();
    super.dispose();
  }
}

class _SettingsFile {
  _SettingsFile(this.file);

  final File file;

  Future<AsrSettings> load() async {
    if (!await file.exists()) return const AsrSettings();
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map<String, dynamic>) return const AsrSettings();
    return AsrSettings.fromJson(decoded);
  }

  Future<void> write(AsrSettings settings) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(settings.toJson()));
  }

  Future<AsrSettings> read() => load();
}

class _GatedSettingsSaver {
  _GatedSettingsSaver(this.store);

  final _SettingsFile store;
  final List<AsrSettings> saved = <AsrSettings>[];
  int inFlight = 0;
  bool overlapped = false;
  Completer<void>? gate;
  bool gateNext = false;
  Completer<void>? entered;
  Object? failNext;

  Future<void> call(AsrSettings settings) async {
    saved.add(settings);
    inFlight++;
    if (inFlight > 1) overlapped = true;
    try {
      if (gateNext) {
        gateNext = false;
        final currentGate = gate;
        final currentEntered = entered;
        if (currentEntered != null && !currentEntered.isCompleted) {
          currentEntered.complete();
        }
        if (currentGate != null) await currentGate.future;
      }
      final failure = failNext;
      if (failure != null) {
        failNext = null;
        throw failure;
      }
      await store.write(settings);
    } finally {
      inFlight--;
    }
  }
}

/// In-memory persisted settings store with deterministic gates: stands in for
/// the settings JSON while the widget flow runs under FakeAsync.
class _MemoryAsrDisk {
  _MemoryAsrDisk(this.stored);

  AsrSettings stored;
  final List<AsrSettings> saved = <AsrSettings>[];
  final Map<int, Completer<void>> gates = <int, Completer<void>>{};
  int started = 0;
  int active = 0;
  int maxActive = 0;

  Future<AsrSettings> load() async => stored;

  Future<void> save(AsrSettings next) async {
    final call = ++started;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      final gate = gates[call];
      if (gate != null) await gate.future;
      stored = next;
      saved.add(next);
    } finally {
      active--;
    }
  }

  void releaseAll() {
    for (final gate in gates.values) {
      if (!gate.isCompleted) gate.complete();
    }
  }
}

/// Secret-save journal without real-file I/O under FakeAsync.
class _MemorySecretSaveJournal extends AsrSecretSaveJournal {
  const _MemorySecretSaveJournal();

  @override
  Future<AsrSecretSaveRecord?> read() async => null;

  @override
  Future<bool> exists() async => false;

  @override
  Future<bool> mark({required String op, String? targetRef}) async => true;

  @override
  Future<bool> clear() async => true;
}

class _AsrUiController extends RecorderController {
  _AsrUiController() : super(loadPersistedState: false) {
    asrEnabled = true;
  }

  AsrSettings settings = const AsrSettings(
    enabled: true,
    baseUrl: 'https://asr.example/v1',
    model: 'm',
    language: 'zh',
    chunkSeconds: 6,
    timeoutMs: 15000,
    mode: AsrMode.batch,
  );
  Completer<AsrSettingsApplyResult>? saveGate;
  int saveCalls = 0;
  int testCalls = 0;
  final List<bool> toggleValues = <bool>[];

  @override
  Future<AsrSettings> loadAsrSettings() async => settings;

  @override
  Future<AsrProfilesDocument> loadAsrProfiles() async =>
      AsrProfilesDocument.empty;

  @override
  Future<AsrSettingsApplyResult> saveAsrSettings(
    AsrSettings candidate, {
    String? apiKey,
    bool clearKey = false,
  }) async {
    saveCalls++;
    final gate = saveGate;
    if (gate != null) return gate.future;
    return AsrSettingsApplyResult(
      ok: true,
      message: '已保存。',
      settings: candidate,
    );
  }

  @override
  Future<void> setAsrEnabled(bool value) async {
    toggleValues.add(value);
    asrEnabled = value;
    notifyListeners();
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) async {
    testCalls++;
    return const AsrTranscriptionTestResult(
      kind: AsrTranscriptionTestKind.success,
      message: 'ok',
      text: 'ok',
    );
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrTranscription({
    required String baseUrl,
    required String model,
    required String language,
    required int timeoutMs,
    String? apiKey,
    AsrApiProtocol protocol = AsrApiProtocol.openAi,
  }) async {
    testCalls++;
    return const AsrTranscriptionTestResult(
      kind: AsrTranscriptionTestKind.success,
      message: 'ok',
      text: 'ok',
    );
  }
}
