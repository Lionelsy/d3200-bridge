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
    // A missing file is a new install, so the one-time notice is unseen.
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

  group('auto-delete notice flag', () {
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

  group('autoGenerateWav (storage format)', () {
    test('is off by default and never writes its key', () {
      expect(const AppSettings().autoGenerateWav, isFalse);
      expect(AppSettings.fromJson(const {}).autoGenerateWav, isFalse);
      expect(
        const AppSettings().toJson(),
        isNot(contains('autoGenerateWav')),
        reason: 'an untouched file keeps the original three-key shape',
      );
    });

    test('only a JSON boolean true opts in', () {
      expect(
        AppSettings.fromJson(const {'autoGenerateWav': true}).autoGenerateWav,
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
          AppSettings.fromJson({'autoGenerateWav': value}).autoGenerateWav,
          isFalse,
          reason:
              'a hand-edited or corrupted value ($value) must not start '
              'generating derived WAVs',
        );
      }
    });

    test('round-trip holds the opt-in and copyWith can turn it off', () {
      const original = AppSettings(autoGenerateWav: true);
      expect(AppSettings.fromJson(original.toJson()).autoGenerateWav, isTrue);

      expect(
        original.copyWith(audioProfile: 'far').autoGenerateWav,
        isTrue,
        reason: 'copyWith forwards the field unless it is overwritten',
      );

      final off = original.copyWith(autoGenerateWav: false);
      expect(off.autoGenerateWav, isFalse);
      expect(off.toJson(), isNot(contains('autoGenerateWav')));
    });

    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('app-settings-wav-');
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    test('a file with the key loads in place (not treated as legacy)', () async {
      const raw =
          '{\n'
          '  "autoRealtime": false,\n'
          '  "audioProfile": "far",\n'
          '  "autoDeleteDeviceRecordings": true,\n'
          '  "autoGenerateWav": true\n'
          '}';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoGenerateWav, isTrue);
      expect(await file.readAsString(), raw);
      expect(
        await File('${file.path}.legacy.bak').exists(),
        isFalse,
        reason: 'autoGenerateWav must be part of the current schema',
      );
    });

    test('a damaged file fails closed with the flag off', () async {
      const raw = '{ not json';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoGenerateWav, isFalse);
      expect(
        await file.readAsString(),
        raw,
        reason: 'a failed load must leave the damaged bytes untouched',
      );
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

  // Notification, input-guard and layout preferences plus the serialized
  // partial-key write path. The keys are unrelated to the recording fields, so
  // they live in the private preference base class; the public API is still
  // `settings.<key>` / `AppSettings.copyWith`.
  const defaultOnKeys = <String>[
    'systemNotificationsEnabled',
    'notifyRecordingDisconnected',
    'notifyLowBattery',
    'notifyBridgeUnhealthy',
    'notifyTranscriptionDone',
    'notifyInputGuardPaused',
    'alertSoundEnabled',
    'monitorSleepWhenIdle',
  ];
  const optInKeys = <String>[
    'autoRestoreDefaultInput',
  ];
  const newKeys = <String>[...defaultOnKeys, ...optInKeys, 'listPaneWidth'];
  final flagReaders = <String, bool Function(AppSettings)>{
    'systemNotificationsEnabled': (s) => s.systemNotificationsEnabled,
    'notifyRecordingDisconnected': (s) => s.notifyRecordingDisconnected,
    'notifyLowBattery': (s) => s.notifyLowBattery,
    'notifyBridgeUnhealthy': (s) => s.notifyBridgeUnhealthy,
    'notifyTranscriptionDone': (s) => s.notifyTranscriptionDone,
    'notifyInputGuardPaused': (s) => s.notifyInputGuardPaused,
    'alertSoundEnabled': (s) => s.alertSoundEnabled,
    'autoRestoreDefaultInput': (s) => s.autoRestoreDefaultInput,
    'monitorSleepWhenIdle': (s) => s.monitorSleepWhenIdle,
  };

  group('notification and guard preferences', () {
    test('every switch defaults to its documented value', () {
      const settings = AppSettings();
      for (final key in defaultOnKeys) {
        expect(flagReaders[key]!(settings), isTrue, reason: '$key defaults on');
      }
      for (final key in optInKeys) {
        expect(flagReaders[key]!(settings), isFalse, reason: '$key defaults off');
      }
      expect(settings.listPaneWidth, isNull);

      final fromEmpty = AppSettings.fromJson(const {});
      for (final key in defaultOnKeys) {
        expect(flagReaders[key]!(fromEmpty), isTrue, reason: '$key on upgrade');
      }
      for (final key in optInKeys) {
        expect(flagReaders[key]!(fromEmpty), isFalse, reason: '$key on upgrade');
      }
    });

    test('an untouched file never writes one of the new keys', () {
      final json = const AppSettings().toJson();
      for (final key in newKeys) {
        expect(json, isNot(contains(key)), reason: 'default $key must be omitted');
      }
    });

    test('a default-on switch is only written when turned off', () {
      for (final key in defaultOnKeys) {
        final off = AppSettings.fromJson(<String, dynamic>{key: false});
        expect(flagReaders[key]!(off), isFalse, reason: key);
        expect(off.toJson()[key], isFalse, reason: key);
        expect(
          AppSettings.fromJson(off.toJson()).toJson()[key],
          isFalse,
          reason: 'round-trip keeps $key off',
        );
      }
    });

    test('an opt-in switch is only written when turned on', () {
      for (final key in optInKeys) {
        final on = AppSettings.fromJson(<String, dynamic>{key: true});
        expect(flagReaders[key]!(on), isTrue, reason: key);
        expect(on.toJson()[key], isTrue, reason: key);
        expect(
          AppSettings.fromJson(on.toJson()).toJson()[key],
          isTrue,
          reason: 'round-trip keeps $key on',
        );

        final off = AppSettings.fromJson(<String, dynamic>{key: false});
        expect(flagReaders[key]!(off), isFalse);
        expect(off.toJson(), isNot(contains(key)));
      }
    });

    test('hand-edited values never flip a switch', () {
      for (final key in defaultOnKeys) {
        for (final value in <Object?>[
          'false',
          0,
          1,
          null,
          <String, dynamic>{},
          <Object?>[false],
        ]) {
          expect(
            flagReaders[key]!(AppSettings.fromJson(<String, dynamic>{key: value})),
            isTrue,
            reason: '$key=$value must keep the safe default on',
          );
        }
        expect(
          flagReaders[key]!(AppSettings.fromJson(<String, dynamic>{key: false})),
          isFalse,
          reason: 'only a real JSON false turns $key off',
        );
      }

      for (final key in optInKeys) {
        for (final value in <Object?>[
          'true',
          1,
          0,
          null,
          <String, dynamic>{},
          <Object?>[true],
        ]) {
          expect(
            flagReaders[key]!(AppSettings.fromJson(<String, dynamic>{key: value})),
            isFalse,
            reason: '$key=$value must not opt in',
          );
        }
        expect(
          flagReaders[key]!(AppSettings.fromJson(<String, dynamic>{key: true})),
          isTrue,
          reason: 'only a real JSON true opts into $key',
        );
      }
    });

    test('the pane width accepts only a finite positive number', () {
      final fromInt = AppSettings.fromJson(const {'listPaneWidth': 320});
      expect(fromInt.listPaneWidth, 320.0);
      expect(fromInt.listPaneWidth, isA<double>());
      expect(
        AppSettings.fromJson(const {'listPaneWidth': 320.5}).listPaneWidth,
        320.5,
      );

      for (final raw in <Object?>[
        0,
        -1,
        0.0,
        -2.5,
        double.nan,
        double.infinity,
        double.negativeInfinity,
        '320',
        true,
        null,
        <dynamic>[],
      ]) {
        expect(
          AppSettings.fromJson(<String, dynamic>{'listPaneWidth': raw})
              .listPaneWidth,
          isNull,
          reason: 'listPaneWidth=$raw must not be accepted',
        );
      }
    });

    test('copyWith distinguishes "keep" from "clear" for the pane width', () {
      const original = AppSettings(listPaneWidth: 400.0);

      expect(original.listPaneWidth, 400.0);
      expect(original.toJson()['listPaneWidth'], 400.0);
      expect(original.copyWith(audioProfile: 'far').listPaneWidth, 400.0);
      expect(original.copyWith(listPaneWidth: 320).listPaneWidth, 320.0);

      final cleared = original.copyWith(listPaneWidth: null);
      expect(cleared.listPaneWidth, isNull);
      expect(cleared.toJson(), isNot(contains('listPaneWidth')));
      expect(
        original.copyWith(listPaneWidth: 0).toJson(),
        isNot(contains('listPaneWidth')),
        reason: 'a non-positive width is never persisted',
      );
    });

    test('copyWith preserves every new preference', () {
      const original = AppSettings(
        systemNotificationsEnabled: false,
        notifyRecordingDisconnected: false,
        notifyLowBattery: false,
        notifyBridgeUnhealthy: false,
        notifyTranscriptionDone: false,
        notifyInputGuardPaused: false,
        alertSoundEnabled: false,
        autoRestoreDefaultInput: true,
        monitorSleepWhenIdle: false,
        wifiJoinMode: WifiJoinMode.manual,
        listPaneWidth: 320.0,
      );

      final updated = original.copyWith(audioProfile: 'far');

      expect(updated.audioProfile, 'far');
      expect(updated.listPaneWidth, 320.0);
      expect(updated.wifiJoinMode, WifiJoinMode.manual);
      for (final entry in flagReaders.entries) {
        expect(entry.value(updated), entry.value(original), reason: entry.key);
      }
    });

    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('app-settings-prefs-');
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

    test('a file carrying only new keys is not treated as legacy', () async {
      const raw =
          '{\n'
          '  "autoRealtime": false,\n'
          '  "monitorSleepWhenIdle": false,\n'
          '  "wifiJoinMode": "manual",\n'
          '  "listPaneWidth": 320.0,\n'
          '  "notifyLowBattery": false\n'
          '}';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.monitorSleepWhenIdle, isFalse);
      expect(loaded.wifiJoinMode, WifiJoinMode.manual);
      expect(loaded.listPaneWidth, 320.0);
      expect(loaded.notifyLowBattery, isFalse);
      expect(await file.readAsString(), raw);
      expect(
        await File('${file.path}.legacy.bak').exists(),
        isFalse,
        reason: 'the new keys are part of the current schema',
      );
    });

    test('legacy sanitize keeps non-default new keys', () async {
      await file.writeAsString(
        jsonEncode(const {
          'speechProvider': 'soniox',
          'sonioxApiKey': 'sk-legacy-secret',
          'monitorSleepWhenIdle': false,
          'wifiJoinMode': 'manual',
          'listPaneWidth': 360.5,
          'alertSoundEnabled': false,
        }),
      );

      final loaded = await AppSettingsStore.load();

      expect(loaded.monitorSleepWhenIdle, isFalse);
      expect(loaded.wifiJoinMode, WifiJoinMode.manual);
      expect(loaded.listPaneWidth, 360.5);
      expect(loaded.alertSoundEnabled, isFalse);

      final rewritten =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(rewritten['monitorSleepWhenIdle'], isFalse);
      expect(rewritten['wifiJoinMode'], 'manual');
      expect(rewritten['listPaneWidth'], 360.5);
      expect(rewritten['alertSoundEnabled'], isFalse);
      expect(rewritten.keys.toSet(), {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
        'alertSoundEnabled',
        'monitorSleepWhenIdle',
        'wifiJoinMode',
        'listPaneWidth',
      });
      expect(await file.readAsString(), isNot(contains('sk-legacy-secret')));
      expect(await File('${file.path}.legacy.bak').exists(), isTrue);
    });

    test('a damaged file fails closed on auto-delete but keeps the alerts on', () async {
      const raw = '{ not json';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteDeviceRecordings, isFalse);
      for (final key in defaultOnKeys) {
        expect(
          flagReaders[key]!(loaded),
          isTrue,
          reason: 'a damaged file must not silently mute $key',
        );
      }
      for (final key in optInKeys) {
        expect(flagReaders[key]!(loaded), isFalse, reason: key);
      }
      expect(loaded.listPaneWidth, isNull);
      expect(await file.readAsString(), raw);
    });
  });

  group('AppSettingsStore.update', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('app-settings-update-');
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

    test('update writes the mutated key over the current file', () async {
      await file.writeAsString(
        jsonEncode(const {
          'autoRealtime': false,
          'audioProfile': 'far',
          'autoDeleteDeviceRecordings': false,
        }),
      );

      await AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );

      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['monitorSleepWhenIdle'], isFalse);
      expect(json['autoRealtime'], isFalse);
      expect(json['audioProfile'], 'far');
      expect(json['autoDeleteDeviceRecordings'], isFalse);
      expect(
        await File('${file.path}.legacy.bak').exists(),
        isFalse,
        reason: 'a clean file has nothing to back up',
      );
    });

    test('update starts from the documented defaults when no file exists', () async {
      await AppSettingsStore.update(
        (current) => current.copyWith(autoRestoreDefaultInput: true),
        strict: true,
      );

      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['autoRestoreDefaultInput'], isTrue);
      expect(json['autoRealtime'], isTrue);
      expect(json['audioProfile'], 'shirt');
      expect(json['autoDeleteDeviceRecordings'], isTrue);
    });

    test('update on a damaged file keeps the bytes and fails closed', () async {
      const raw = '{"autoRealtime":true,"autoDeleteDeviceRecordings":true,';
      await file.writeAsString(raw);

      await AppSettingsStore.update(
        (current) => current.copyWith(systemNotificationsEnabled: false),
        strict: true,
      );

      final backup = File('${file.path}.corrupt.bak');
      expect(await backup.exists(), isTrue);
      expect(
        await backup.readAsString(),
        raw,
        reason: 'the damaged bytes must stay recoverable',
      );

      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['systemNotificationsEnabled'], isFalse);
      expect(
        json['autoDeleteDeviceRecordings'],
        isFalse,
        reason: 'an untrusted file cannot re-arm destructive deletion',
      );
      expect(json['autoRealtime'], isTrue);
    });

    test('update strips legacy keys and keeps exactly one backup', () async {
      const raw =
          '{"speechProvider":"soniox","sonioxApiKey":"sk-legacy-secret",'
          '"autoRealtime":false}';
      await file.writeAsString(raw);

      await AppSettingsStore.update(
        (current) => current.copyWith(wifiJoinMode: WifiJoinMode.manual),
        strict: true,
      );

      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['wifiJoinMode'], 'manual');
      expect(json['autoRealtime'], isFalse);
      expect(json.containsKey('speechProvider'), isFalse);
      expect(json.containsKey('sonioxApiKey'), isFalse);
      expect(await file.readAsString(), isNot(contains('sk-legacy-secret')));

      final backups = directory
          .listSync()
          .whereType<File>()
          .where((entry) => entry.path.endsWith('.legacy.bak'))
          .toList();
      expect(backups, hasLength(1));
      expect(
        await backups.single.readAsString(),
        raw,
        reason: 'the pre-sanitize file stays recoverable',
      );
    });

    test('update never rewrites a path that is not a regular file', () async {
      final path = File('${directory.path}/settings_as_directory');
      await Directory(path.path).create();
      AppSettingsStore.debugFileOverride = path;

      await AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: true),
      );
      expect(await FileSystemEntity.isDirectory(path.path), isTrue);

      await expectLater(
        AppSettingsStore.update(
          (current) => current.copyWith(monitorSleepWhenIdle: true),
          strict: true,
        ),
        throwsA(anything),
      );
      expect(await FileSystemEntity.isDirectory(path.path), isTrue);
    });

    test('update does not write when mutate throws', () async {
      const raw = '{\n  "autoRealtime": false\n}';
      await file.writeAsString(raw);

      await expectLater(
        AppSettingsStore.update(
          (current) => throw StateError('do not write'),
          strict: true,
        ),
        throwsStateError,
      );
      expect(await file.readAsString(), raw);

      await AppSettingsStore.update(
        (current) => throw StateError('do not write'),
      );
      expect(await file.readAsString(), raw);
    });

    test('two queued updates both land', () async {
      final first = AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );
      final second = AppSettingsStore.update(
        (current) => current.copyWith(wifiJoinMode: WifiJoinMode.manual),
        strict: true,
      );
      await Future.wait(<Future<void>>[first, second]);
      await AppSettingsStore.debugDrainPendingWrites();

      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['monitorSleepWhenIdle'], isFalse);
      expect(
        json['wifiJoinMode'],
        'manual',
        reason: 'the second write must not lose the first mutation',
      );
    });

    test('a queued update survives a concurrent legacy sanitize', () async {
      const raw =
          '{"speechProvider":"soniox","sonioxApiKey":"sk-legacy-secret",'
          '"autoRealtime":false,"audioProfile":"far",'
          '"autoDeleteDeviceRecordings":false}';
      await file.writeAsString(raw);

      // The startup load and the preference write are started in the same
      // turn: the load may still enqueue its legacy rewrite after the update
      // already wrote the new key.
      final load = AppSettingsStore.load();
      final update = AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );
      await Future.wait(<Future<void>>[
        load.then((_) {}),
        update,
      ]);
      await AppSettingsStore.debugDrainPendingWrites();

      final rewritten =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(
        rewritten['monitorSleepWhenIdle'],
        isFalse,
        reason: 'the startup sanitize must not overwrite the new key',
      );
      expect(rewritten['autoRealtime'], isFalse);
      expect(rewritten['audioProfile'], 'far');
      expect(rewritten['autoDeleteDeviceRecordings'], isFalse);
      expect(
        rewritten.keys.where(
          (key) => key == 'speechProvider' || key == 'sonioxApiKey',
        ),
        isEmpty,
      );

      final backups = directory
          .listSync()
          .whereType<File>()
          .where((entry) => entry.path.endsWith('.legacy.bak'))
          .toList();
      expect(backups, hasLength(1), reason: 'only the first backup is kept');
      expect(await backups.single.readAsString(), raw);
    });

    test('invalid UTF-8 bytes fail closed on load and recover via update with backup', () async {
      final badBytes = <int>[0xFF, 0xFE, 0x80, 0x00, 0x7B];
      await file.writeAsBytes(badBytes);

      final loaded = await AppSettingsStore.load();
      expect(loaded.autoDeleteDeviceRecordings, isFalse);
      expect(loaded.wifiJoinMode, WifiJoinMode.manual);
      final backup = File('${file.path}.corrupt.bak');
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsBytes(), badBytes);

      // Update must treat invalid UTF-8 as FormatException, back up, and recover
      // from fail-closed baseline instead of throwing FileSystemException forever.
      await backup.delete();
      await AppSettingsStore.update(
        (current) => current.copyWith(silentStart: true),
        strict: true,
      );
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsBytes(), badBytes);
      final recovered = await AppSettingsStore.load();
      expect(recovered.silentStart, isTrue);
      expect(recovered.autoDeleteDeviceRecordings, isFalse);
    });

    test('EACCES on parent directory fails closed instead of defaulting to auto-delete', () async {
      final uid = Process.runSync('id', ['-u']).stdout.toString().trim();
      if (Platform.isWindows || uid == '0') return;
      final lockedDir = Directory('${directory.path}/locked')..createSync();
      final lockedFile = File('${lockedDir.path}/app_settings.json')
        ..writeAsStringSync('{"autoDeleteDeviceRecordings": false}');
      AppSettingsStore.debugFileOverride = lockedFile;
      await Process.run('chmod', ['000', lockedDir.path]);
      addTearDown(() async {
        await Process.run('chmod', ['755', lockedDir.path]);
      });

      final loaded = await AppSettingsStore.load();
      expect(
        loaded.autoDeleteDeviceRecordings,
        isFalse,
        reason: 'EACCES must never be mistaken for a missing file',
      );
      expect(loaded.wifiJoinMode, WifiJoinMode.manual);

      await expectLater(
        AppSettingsStore.update(
          (current) => current.copyWith(silentStart: true),
          strict: true,
        ),
        throwsA(isA<FileSystemException>()),
      );
    });
  });
}
