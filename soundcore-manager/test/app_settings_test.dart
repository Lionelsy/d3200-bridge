import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('settings default to a usable recording configuration', () {
    final settings = AppSettings.fromJson(const {});

    expect(settings.autoRealtime, isTrue);
    expect(settings.audioProfile, 'shirt');
    expect(settings.autoDeleteDeviceRecordings, isTrue);
    // B12: a missing file is a new install, so the one-time notice is unseen.
    // This must not change the documented auto-delete default above.
    expect(settings.autoDeleteNoticeSeen, isFalse);
    expect(settings.pendingDeviceDeletes, isEmpty);
  });

  test('recording settings round-trip through JSON', () {
    const original = AppSettings(
      autoRealtime: false,
      audioProfile: 'close',
      autoDeleteDeviceRecordings: false,
      autoDeleteNoticeSeen: true,
      pendingDeviceDeletes: [7, 42],
    );

    final restored = AppSettings.fromJson(original.toJson());

    expect(restored.autoRealtime, isFalse);
    expect(restored.audioProfile, 'close');
    expect(restored.autoDeleteDeviceRecordings, isFalse);
    expect(restored.autoDeleteNoticeSeen, isTrue);
    expect(restored.pendingDeviceDeletes, [7, 42]);
  });

  test('written settings contain no speech or API-key fields', () {
    final legacy = AppSettings.fromJson(const {
      'speechProvider': 'moss',
      'sonioxApiKey': 'soniox-key',
      'mossApiKey': 'moss-key',
      'sttMode': 'translation',
      'translationTargetLanguage': 'ja',
      'ownerLanguage': 'zh',
      'guestLanguage': 'en',
      'transcriptLanguage': 'auto',
      'autoTranscribe': true,
      'xaiApiKey': 'obsolete',
    });

    expect(legacy.toJson(), {
      'autoRealtime': true,
      'audioProfile': 'shirt',
      'autoDeleteDeviceRecordings': true,
    });
  });

  test('pending device deletes ignore invalid and duplicate ids', () {
    final settings = AppSettings.fromJson(const {
      'pendingDeviceDeletes': [3, 0, -1, 3, 'x', 9.0],
    });

    expect(settings.pendingDeviceDeletes, [3, 9]);
    expect(
      settings.copyWith(pendingDeviceDeletes: const []).toJson(),
      isNot(contains('pendingDeviceDeletes')),
    );
  });

  test('copyWith changes one setting without disturbing the others', () {
    const original = AppSettings(
      autoRealtime: false,
      audioProfile: 'far',
      autoDeleteDeviceRecordings: false,
      pendingDeviceDeletes: [5],
    );

    final updated = original.copyWith(audioProfile: 'close');

    expect(updated.audioProfile, 'close');
    expect(updated.autoRealtime, isFalse);
    expect(updated.autoDeleteDeviceRecordings, isFalse);
    expect(updated.pendingDeviceDeletes, [5]);
  });

  group('B12 auto-delete notice flag', () {
    test('is unseen by default and never changes auto-delete itself', () {
      final settings = AppSettings.fromJson(const {});

      expect(settings.autoDeleteNoticeSeen, isFalse);
      expect(
        settings.autoDeleteDeviceRecordings,
        isTrue,
        reason:
            'the disclosure flag is UI state; auto-delete keeps its default',
      );
      expect(
        const AppSettings().toJson(),
        isNot(contains('autoDeleteNoticeSeen')),
        reason: 'an unseen notice must not add a key to untouched settings',
      );
    });

    test('only a JSON boolean true counts as already seen', () {
      expect(
        AppSettings.fromJson(const {'autoDeleteNoticeSeen': true})
            .autoDeleteNoticeSeen,
        isTrue,
      );

      for (final value in <Object?>[
        false,
        'true',
        'false',
        1,
        0,
        null,
        <String, dynamic>{},
        <Object?>[true],
      ]) {
        expect(
          AppSettings.fromJson({'autoDeleteNoticeSeen': value})
              .autoDeleteNoticeSeen,
          isFalse,
          reason:
              'a hand-edited or partially corrupted value ($value) must not '
              'hide the disclosure',
        );
      }
    });

    test('toJson writes the key only after the notice was dismissed', () {
      const dismissed = AppSettings(autoDeleteNoticeSeen: true);
      expect(dismissed.toJson()['autoDeleteNoticeSeen'], isTrue);

      const unseen = AppSettings();
      expect(unseen.toJson(), isNot(contains('autoDeleteNoticeSeen')));
    });

    test('copyWith preserves the flag unless explicitly changed', () {
      const seen = AppSettings(autoDeleteNoticeSeen: true);

      expect(seen.copyWith(audioProfile: 'far').autoDeleteNoticeSeen, isTrue);
      expect(
        seen.copyWith(autoDeleteDeviceRecordings: false).autoDeleteNoticeSeen,
        isTrue,
      );
      expect(
        seen.copyWith(autoDeleteNoticeSeen: false).autoDeleteNoticeSeen,
        isFalse,
      );
    });
  });

  group('AppSettingsStore file', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('app-settings-test-');
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      await directory.delete(recursive: true);
    });

    test('load of a missing file uses defaults', () async {
      final loaded = await AppSettingsStore.load();

      expect(loaded.autoRealtime, isTrue);
      expect(loaded.audioProfile, 'shirt');
      expect(loaded.autoDeleteDeviceRecordings, isTrue);
      expect(
        loaded.autoDeleteNoticeSeen,
        isFalse,
        reason: 'a new install has not seen the one-time disclosure yet',
      );
      expect(loaded.pendingDeviceDeletes, isEmpty);
    });

    test('a dismissed notice is restored on the next launch', () async {
      await AppSettingsStore.save(
        const AppSettings(autoRealtime: false, autoDeleteNoticeSeen: true),
        strict: true,
      );

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteNoticeSeen, isTrue);
      expect(loaded.autoDeleteDeviceRecordings, isTrue);
      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['autoDeleteNoticeSeen'], isTrue);
    });

    test(
      'a settings file without the notice key is not treated as legacy',
      () async {
        // The new key is in [_allowedKeys], so a file written before it
        // existed must load in place: no .legacy.bak and no rewrite.
        const raw =
            '{\n'
            '  "autoRealtime": false,\n'
            '  "audioProfile": "far",\n'
            '  "autoDeleteDeviceRecordings": false\n'
            '}';
        await file.writeAsString(raw);

        final loaded = await AppSettingsStore.load();

        expect(loaded.autoRealtime, isFalse);
        expect(loaded.autoDeleteDeviceRecordings, isFalse);
        expect(
          loaded.autoDeleteNoticeSeen,
          isFalse,
          reason: 'an upgraded install still gets the one-time notice',
        );
        expect(await file.readAsString(), raw);
        expect(
          await File('${file.path}.legacy.bak').exists(),
          isFalse,
          reason: 'the new key being absent is not an unknown/legacy key',
        );
      },
    );

    test('a complete four-key settings file loads in place', () async {
      const raw =
          '{\n'
          '  "autoRealtime": true,\n'
          '  "audioProfile": "far",\n'
          '  "autoDeleteDeviceRecordings": true,\n'
          '  "autoDeleteNoticeSeen": true\n'
          '}';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoRealtime, isTrue);
      expect(loaded.autoDeleteNoticeSeen, isTrue);
      expect(await file.readAsString(), raw);
      expect(
        await File('${file.path}.legacy.bak').exists(),
        isFalse,
        reason: 'the notice key is part of the current schema',
      );
    });

    test('legacy sanitize keeps the dismissed notice flag', () async {
      await file.writeAsString(
        jsonEncode(const {
          'speechProvider': 'soniox',
          'sonioxApiKey': 'sk-legacy-secret',
          'autoRealtime': false,
          'autoDeleteNoticeSeen': true,
        }),
      );

      final loaded = await AppSettingsStore.load();
      expect(loaded.autoDeleteNoticeSeen, isTrue);

      final rewritten =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(rewritten.keys.toSet(), {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
        'autoDeleteNoticeSeen',
      });
      expect(
        rewritten['autoDeleteNoticeSeen'],
        isTrue,
        reason: 'stripping legacy keys must not resurrect a dismissed notice',
      );
      expect(await file.readAsString(), isNot(contains('sk-legacy-secret')));
      final backup = File('${file.path}.legacy.bak');
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsString(), contains('sk-legacy-secret'));
    });

    test(
      'legacy API keys are dropped the next time settings are saved',
      () async {
        await file.writeAsString(
          jsonEncode(const {
            'speechProvider': 'soniox',
            'sonioxApiKey': 'secret',
            'mossApiKey': 'secret',
            'sttMode': 'conversation',
            'autoRealtime': false,
            'audioProfile': 'far',
            'autoDeleteDeviceRecordings': false,
          }),
        );

        final loaded = await AppSettingsStore.load();
        expect(loaded.autoRealtime, isFalse);
        expect(loaded.audioProfile, 'far');
        expect(loaded.autoDeleteDeviceRecordings, isFalse);

        await AppSettingsStore.save(loaded, strict: true);

        final json =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        expect(json.keys.toSet(), {
          'autoRealtime',
          'audioProfile',
          'autoDeleteDeviceRecordings',
        });
        expect(await file.readAsString(), isNot(contains('secret')));
      },
    );

    test('a load alone sanitizes legacy keys and keeps a backup', () async {
      await file.writeAsString(
        jsonEncode(const {
          'speechProvider': 'soniox',
          'sonioxApiKey': 'sk-legacy-secret',
          'sttMode': 'conversation',
          'autoRealtime': false,
          'audioProfile': 'far',
          'autoDeleteDeviceRecordings': false,
        }),
      );

      // This is the startup path: RecorderController calls load() before the
      // user can open the settings screen, so load itself must clean the file.
      final loaded = await AppSettingsStore.load();
      expect(loaded.autoRealtime, isFalse);
      expect(loaded.audioProfile, 'far');
      expect(loaded.autoDeleteDeviceRecordings, isFalse);

      final raw = await file.readAsString();
      final json = jsonDecode(raw) as Map<String, dynamic>;
      expect(json.keys.toSet(), {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
      });
      expect(raw, isNot(contains('sk-legacy-secret')));
      expect(raw, isNot(contains('sttMode')));

      final backup = File('${file.path}.legacy.bak');
      expect(await backup.exists(), isTrue);
      expect(
        await backup.readAsString(),
        contains('sk-legacy-secret'),
        reason: 'the pre-sanitize file must stay recoverable for rollback',
      );
    });

    test('a saved configuration is restored on the next launch', () async {
      await AppSettingsStore.save(
        const AppSettings(
          autoRealtime: false,
          audioProfile: 'close',
          autoDeleteDeviceRecordings: false,
          pendingDeviceDeletes: [11],
        ),
        strict: true,
      );

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoRealtime, isFalse);
      expect(loaded.audioProfile, 'close');
      expect(loaded.autoDeleteDeviceRecordings, isFalse);
      expect(loaded.pendingDeviceDeletes, [11]);
    });
  });

  group('window preferences (silent start / hide on close)', () {
    test('default to silentStart=false and hideOnClose=true', () {
      const settings = AppSettings();
      expect(settings.silentStart, isFalse);
      expect(settings.hideOnClose, isTrue);

      final fromEmpty = AppSettings.fromJson(const {});
      expect(fromEmpty.silentStart, isFalse);
      expect(fromEmpty.hideOnClose, isTrue);
    });

    test('round-trip preserves non-default window preferences', () {
      const original = AppSettings(silentStart: true, hideOnClose: false);

      final restored = AppSettings.fromJson(original.toJson());

      expect(restored.silentStart, isTrue);
      expect(restored.hideOnClose, isFalse);
      // Window preferences must not disturb the recording settings.
      expect(restored.autoRealtime, original.autoRealtime);
      expect(restored.audioProfile, original.audioProfile);
      expect(
        restored.autoDeleteDeviceRecordings,
        original.autoDeleteDeviceRecordings,
      );
      expect(restored.autoDeleteNoticeSeen, original.autoDeleteNoticeSeen);
      expect(restored.pendingDeviceDeletes, original.pendingDeviceDeletes);
    });

    test('copyWith preserves and updates window preferences independently', () {
      const original = AppSettings(silentStart: true, hideOnClose: false);

      final audioChanged = original.copyWith(audioProfile: 'far');
      expect(audioChanged.silentStart, isTrue);
      expect(audioChanged.hideOnClose, isFalse);

      final silentDisabled = original.copyWith(silentStart: false);
      expect(silentDisabled.silentStart, isFalse);
      expect(silentDisabled.hideOnClose, isFalse);

      final hideEnabled = original.copyWith(hideOnClose: true);
      expect(hideEnabled.silentStart, isTrue);
      expect(hideEnabled.hideOnClose, isTrue);
    });

    test('an untouched file keeps exactly the original three keys', () {
      expect(const AppSettings().toJson(), {
        'autoRealtime': true,
        'audioProfile': 'shirt',
        'autoDeleteDeviceRecordings': true,
      });

      final silent = const AppSettings(silentStart: true).toJson();
      expect(silent['silentStart'], isTrue);
      expect(silent, isNot(contains('hideOnClose')));

      final noHide = const AppSettings(hideOnClose: false).toJson();
      expect(noHide['hideOnClose'], isFalse);
      expect(noHide, isNot(contains('silentStart')));
    });

    test('silentStart accepts only the JSON boolean true', () {
      expect(
        AppSettings.fromJson(const {'silentStart': true}).silentStart,
        isTrue,
      );

      for (final value in <Object?>[
        false,
        'true',
        'false',
        1,
        0,
        null,
        <String, dynamic>{},
        <Object?>[true],
      ]) {
        expect(
          AppSettings.fromJson({'silentStart': value}).silentStart,
          isFalse,
          reason:
              'a hand-edited or corrupted value ($value) must never start the '
              'app silently',
        );
      }
    });

    test('hideOnClose only leaves hide mode on a JSON boolean false', () {
      expect(
        AppSettings.fromJson(const {'hideOnClose': false}).hideOnClose,
        isFalse,
      );

      for (final value in <Object?>[
        true,
        'false',
        'true',
        1,
        0,
        null,
        <String, dynamic>{},
        <Object?>[false],
      ]) {
        expect(
          AppSettings.fromJson({'hideOnClose': value}).hideOnClose,
          isTrue,
          reason:
              'a missing/corrupted value ($value) must keep the existing '
              'close-to-menu-bar behaviour instead of quitting the app',
        );
      }
    });

    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('app-settings-window-');
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    test('an old three-key file loads in place with window defaults', () async {
      const raw =
          '{\n'
          '  "autoRealtime": false,\n'
          '  "audioProfile": "far",\n'
          '  "autoDeleteDeviceRecordings": true\n'
          '}';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.silentStart, isFalse);
      expect(loaded.hideOnClose, isTrue);
      expect(await file.readAsString(), raw);
      expect(
        await File('${file.path}.legacy.bak').exists(),
        isFalse,
        reason: 'the window keys being absent is not a legacy-file signal',
      );
    });

    test('window preference keys are not mistaken for legacy keys', () async {
      const raw =
          '{\n'
          '  "autoRealtime": false,\n'
          '  "audioProfile": "far",\n'
          '  "autoDeleteDeviceRecordings": true,\n'
          '  "silentStart": true,\n'
          '  "hideOnClose": false\n'
          '}';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.silentStart, isTrue);
      expect(loaded.hideOnClose, isFalse);
      expect(await file.readAsString(), raw);
      expect(
        await File('${file.path}.legacy.bak').exists(),
        isFalse,
        reason: 'both window keys must be part of the current schema',
      );
    });

    test('saving window preferences round-trips them through disk', () async {
      await AppSettingsStore.save(
        const AppSettings(silentStart: true, hideOnClose: false),
        strict: true,
      );

      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['silentStart'], isTrue);
      expect(json['hideOnClose'], isFalse);

      final loaded = await AppSettingsStore.load();
      expect(loaded.silentStart, isTrue);
      expect(loaded.hideOnClose, isFalse);
    });

    test('legacy sanitize keeps non-default window preferences', () async {
      await file.writeAsString(
        jsonEncode(const {
          'speechProvider': 'soniox',
          'sonioxApiKey': 'sk-legacy-secret',
          'silentStart': true,
          'hideOnClose': false,
        }),
      );

      final loaded = await AppSettingsStore.load();

      expect(loaded.silentStart, isTrue);
      expect(loaded.hideOnClose, isFalse);
      final rewritten =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(rewritten.keys.toSet(), {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
        'silentStart',
        'hideOnClose',
      });
      expect(rewritten['silentStart'], isTrue);
      expect(rewritten['hideOnClose'], isFalse);
      expect(await file.readAsString(), isNot(contains('sk-legacy-secret')));
      expect(await File('${file.path}.legacy.bak').exists(), isTrue);
    });

    test('a damaged file fails closed for window preferences too', () async {
      const raw =
          '{"autoDeleteDeviceRecordings":true,"silentStart":true,'
          '"hideOnClose":false,';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(
        loaded.autoDeleteDeviceRecordings,
        isFalse,
        reason: 'existing fail-closed contract is unchanged',
      );
      expect(
        loaded.silentStart,
        isFalse,
        reason: 'an untrusted file cannot opt the app into silent startup',
      );
      expect(
        loaded.hideOnClose,
        isTrue,
        reason: 'an untrusted file cannot make the close button quit the app',
      );
      expect(
        await file.readAsString(),
        raw,
        reason: 'a failed load must leave the damaged bytes untouched',
      );
    });
  });
}
