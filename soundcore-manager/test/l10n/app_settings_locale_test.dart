import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_controls_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    AppL10n.apply(const Locale('zh'));
  });

  tearDown(() {
    AppL10n.apply(const Locale('zh'));
  });

  group('AppSettings appLocale JSON', () {
    test('defaults to system and keeps the untouched three-key shape', () {
      const settings = AppSettings();
      expect(settings.appLocale, AppLocale.system);

      final json = settings.toJson();
      expect(json.keys.toSet(), const <String>{
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
      }, reason: 'the default system preference must not be written');
      expect(json.containsKey('appLocale'), isFalse);
    });

    test('explicit en and zh are written and parsed back', () {
      for (final value in const <AppLocale>[AppLocale.en, AppLocale.zh]) {
        final settings = AppSettings(appLocale: value);
        final json = settings.toJson();
        expect(json['appLocale'], value.persistedName);

        final restored = AppSettings.fromJson(json);
        expect(restored.appLocale, value);
        expect(restored.autoRealtime, settings.autoRealtime);
        expect(restored.audioProfile, settings.audioProfile);
        expect(
          restored.autoDeleteDeviceRecordings,
          settings.autoDeleteDeviceRecordings,
        );
      }
    });

    test('unknown or wrong-typed values fall back to system', () {
      for (final raw in <Object?>[
        null,
        '',
        'fr',
        'ZH',
        'en-US',
        0,
        3,
        1.5,
        true,
        false,
        <String, dynamic>{},
        <Object?>['en'],
      ]) {
        expect(
          AppSettings.fromJson(<String, dynamic>{'appLocale': raw}).appLocale,
          AppLocale.system,
          reason: 'raw appLocale value "$raw" must fall back to system',
        );
      }
    });

    test('copyWith updates and preserves appLocale', () {
      const original = AppSettings(appLocale: AppLocale.en);

      expect(original.copyWith(audioProfile: 'far').appLocale, AppLocale.en);
      expect(
        original.copyWith(audioProfile: 'far', silentStart: true).appLocale,
        AppLocale.en,
      );

      final zh = original.copyWith(appLocale: AppLocale.zh);
      expect(zh.appLocale, AppLocale.zh);
      expect(zh.toJson()['appLocale'], 'zh');

      final system = original.copyWith(appLocale: AppLocale.system);
      expect(system.appLocale, AppLocale.system);
      expect(system.toJson().containsKey('appLocale'), isFalse);
    });

    test('AppSettings still declares exactly the five recording fields', () {
      final source = File('lib/state/app_settings_store.dart')
          .readAsStringSync();
      final block = _classBlock(source, 'AppSettings');

      final fields = <String>{
        for (final match in RegExp(
          r'^\s*final\s+[A-Za-z_][A-Za-z0-9_<>?,\s]*?\s+([A-Za-z_]\w*)\s*;',
          multiLine: true,
        ).allMatches(block))
          match.group(1)!,
      };
      const recordingFields = <String>{
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
        'autoDeleteNoticeSeen',
        'pendingDeviceDeletes',
      };
      expect(
        fields,
        recordingFields,
        reason:
            'the language preference belongs to the private base class; the '
            'recording-field freeze on AppSettings must stay at five fields',
      );

      final ctorStart = block.indexOf('const AppSettings(');
      expect(ctorStart, greaterThanOrEqualTo(0));
      final ctorEnd = block.indexOf('});', ctorStart);
      expect(ctorEnd, greaterThan(ctorStart));
      final ctorParams = <String>{
        for (final match in RegExp(
          r'this\.([A-Za-z_]\w*)',
        ).allMatches(block.substring(ctorStart, ctorEnd)))
          match.group(1)!,
      };
      expect(ctorParams, recordingFields);
    });
  });

  group('AppSettingsStore appLocale file', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('anker_l10n_settings_');
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      await AppSettingsStore.debugDrainPendingWrites();
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    test(
      'a missing file defaults to system and is never created by load',
      () async {
        final loaded = await AppSettingsStore.load();
        expect(loaded.appLocale, AppLocale.system);
        expect(await file.exists(), isFalse);
      },
    );

    test('default system settings keep the three-key file shape', () async {
      await AppSettingsStore.save(const AppSettings(), strict: true);
      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json.keys.toSet(), const <String>{
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
      });
      expect(json.containsKey('appLocale'), isFalse);
      expect((await AppSettingsStore.load()).appLocale, AppLocale.system);
    });

    test('explicit zh and en round-trip through disk', () async {
      for (final value in const <AppLocale>[AppLocale.en, AppLocale.zh]) {
        await AppSettingsStore.save(
          AppSettings(appLocale: value),
          strict: true,
        );
        final raw =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(raw['appLocale'], value.persistedName);
        expect((await AppSettingsStore.load()).appLocale, value);
      }
    });

    test('unknown or wrong-typed appLocale values load as system and leave the '
        'file untouched', () async {
      for (final literal in const <String>[
        '"fr"',
        'null',
        '3',
        'true',
        'false',
        '["en"]',
        '{}',
      ]) {
        final raw = '{"autoRealtime": false, "appLocale": $literal}';
        await file.writeAsString(raw);

        final loaded = await AppSettingsStore.load();
        expect(
          loaded.appLocale,
          AppLocale.system,
          reason: 'appLocale literal $literal must fall back to system',
        );
        expect(
          await file.readAsString(),
          raw,
          reason: 'a damaged preference must not rewrite the file',
        );
        expect(
          await File('${file.path}.legacy.bak').exists(),
          isFalse,
          reason: 'appLocale is an allowed key, never a legacy key',
        );
        expect(await File('${file.path}.corrupt.bak').exists(), isFalse);
      }
    });

    test('a valid appLocale key is not treated as a legacy key', () async {
      const raw = '{"autoRealtime": true, "appLocale": "en"}';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();
      expect(loaded.appLocale, AppLocale.en);
      expect(await file.readAsString(), raw);
      expect(await File('${file.path}.legacy.bak').exists(), isFalse);
    });

    test('legacy sanitize keeps an explicit appLocale', () async {
      const raw =
          '{"appLocale":"zh","speechProvider":"legacy","autoRealtime":false}';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();
      expect(loaded.appLocale, AppLocale.zh);
      expect(loaded.autoRealtime, isFalse);

      final backup = File('${file.path}.legacy.bak');
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsString(), raw);

      final sanitized =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(sanitized['appLocale'], 'zh');
      expect(sanitized['autoRealtime'], isFalse);
      expect(sanitized.containsKey('speechProvider'), isFalse);

      expect((await AppSettingsStore.load()).appLocale, AppLocale.zh);
    });

    test('update changing another key preserves appLocale', () async {
      await file.writeAsString(
        jsonEncode(const <String, Object?>{
          'appLocale': 'en',
          'autoRealtime': true,
        }),
      );

      await AppSettingsStore.update(
        (current) => current.copyWith(silentStart: true),
        strict: true,
      );

      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['appLocale'], 'en');
      expect(json['silentStart'], isTrue);
      expect(await File('${file.path}.legacy.bak').exists(), isFalse);
      expect((await AppSettingsStore.load()).appLocale, AppLocale.en);
    });

    test('update can set appLocale and clear it back to system', () async {
      await file.writeAsString(
        jsonEncode(const <String, Object?>{'autoRealtime': true}),
      );

      await AppSettingsStore.update(
        (current) => current.copyWith(appLocale: AppLocale.en),
        strict: true,
      );
      var json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['appLocale'], 'en');

      await AppSettingsStore.update(
        (current) => current.copyWith(appLocale: AppLocale.system),
        strict: true,
      );
      json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json.containsKey('appLocale'), isFalse);
      expect((await AppSettingsStore.load()).appLocale, AppLocale.system);
    });
  });

  group('RecorderController appLocale', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('anker_l10n_ctrl_');
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      await AppSettingsStore.debugDrainPendingWrites();
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    RecorderController newController({bool loadPersistedState = false}) {
      final c = RecorderController(
        loadPersistedState: loadPersistedState,
        audioProfileSink: (_) async {},
        persistedDeviceLoader: loadPersistedState
            ? () async => (bound: false, device: null, info: null)
            : null,
        loginItemService: SilentLoginItemService(),
        windowPreferencesService: _FakeWindowPreferencesService(),
        audioInputService: RecordingAudioInputService(),
        deviceStartProbeTimeout: const Duration(milliseconds: 30),
        fileListQuietWindow: const Duration(milliseconds: 10),
        fileListPageTimeout: const Duration(milliseconds: 100),
        fileListRunTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(c.dispose);
      return c;
    }

    test('a fresh controller defaults to system', () {
      final c = newController();
      expect(c.appLocale, AppLocale.system);
    });

    test('adopts a persisted appLocale when settings load', () async {
      await file.writeAsString(
        jsonEncode(const <String, Object?>{'appLocale': 'en'}),
      );
      final c = newController(loadPersistedState: true);
      await _until(() => c.settingsReady, reason: 'settings load completes');
      expect(c.appLocale, AppLocale.en);
    });

    test(
      'setAppLocale persists the value, notifies once and skips window sync',
      () async {
        final window = _FakeWindowPreferencesService();
        final c = RecorderController(
          loadPersistedState: false,
          audioProfileSink: (_) async {},
          loginItemService: SilentLoginItemService(),
          windowPreferencesService: window,
          audioInputService: RecordingAudioInputService(),
        );
        addTearDown(c.dispose);

        var notifications = 0;
        c.addListener(() => notifications++);

        final result = await c.setAppLocale(AppLocale.en);
        expect(result.ok, isTrue);
        expect(c.appLocale, AppLocale.en);
        expect(notifications, 1, reason: 'one optimistic notification');

        var json =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(json['appLocale'], 'en');
        expect(
          window.calls,
          isEmpty,
          reason: 'language changes do not touch native window preferences',
        );

        // Repeating the current value is a no-op: no write and no notification.
        final repeat = await c.setAppLocale(AppLocale.en);
        expect(repeat.ok, isTrue);
        expect(notifications, 1);
        json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(json['appLocale'], 'en');

        // Switching back to system removes the key from disk.
        final system = await c.setAppLocale(AppLocale.system);
        expect(system.ok, isTrue);
        expect(c.appLocale, AppLocale.system);
        expect(notifications, 2);
        json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(json.containsKey('appLocale'), isFalse);
      },
    );

    test(
      'setAppLocale rolls back and notifies when the strict save fails',
      () async {
        final c = RecorderController(
          loadPersistedState: false,
          audioProfileSink: (_) async {},
          loginItemService: SilentLoginItemService(),
          windowPreferencesService: _FakeWindowPreferencesService(),
          audioInputService: RecordingAudioInputService(),
        );
        addTearDown(c.dispose);

        // Start from a non-default value so the rollback target is observable.
        final initial = await c.setAppLocale(AppLocale.zh);
        expect(initial.ok, isTrue);
        expect(c.appLocale, AppLocale.zh);
        final savedBefore =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(savedBefore['appLocale'], 'zh');

        var notifications = 0;
        c.addListener(() => notifications++);

        // A missing parent directory makes the strict save throw, like a full
        // disk or a revoked container.
        AppSettingsStore.debugFileOverride = File(
          '${directory.path}/missing-dir/app_settings.json',
        );

        final result = await c.setAppLocale(AppLocale.en);
        expect(result.ok, isFalse);
        expect(result.message, startsWith('保存失败：'));
        expect(
          result.message,
          contains('missing-dir'),
          reason: 'the failure message includes the underlying error',
        );
        expect(c.appLocale, AppLocale.zh, reason: 'memory rolls back');
        expect(
          notifications,
          2,
          reason: 'the optimistic assignment and the rollback each notify',
        );

        // The previously persisted value is untouched.
        AppSettingsStore.debugFileOverride = file;
        final after =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(after['appLocale'], 'zh');
      },
    );
  });
}

Future<void> _until(bool Function() done, {required String reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

String _classBlock(String source, String className) {
  final match = RegExp('class\\s+$className\\b').firstMatch(source);
  expect(match, isNotNull, reason: 'class $className not found');
  final open = source.indexOf('{', match!.start);
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    final ch = source[i];
    if (ch == '{') depth++;
    if (ch == '}') {
      depth--;
      if (depth == 0) return source.substring(open, i + 1);
    }
  }
  fail('unterminated class $className');
}

class _FakeWindowPreferencesService implements WindowPreferencesService {
  final List<({bool silentStart, bool hideOnClose, bool initial})> calls = [];

  @override
  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  }) async {
    calls.add((
      silentStart: silentStart,
      hideOnClose: hideOnClose,
      initial: initial,
    ));
  }

  @override
  Future<bool> startWindowDrag() async => false;

  @override
  Future<bool> titlebarDoubleClick() async => false;
}
