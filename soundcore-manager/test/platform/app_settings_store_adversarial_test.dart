// Adversarial cases for the serialized partial-key settings write path.
//
// `app_settings_test.dart` covers the documented behaviour of every new key and
// the main `update`/legacy/corrupt branches. This file attacks the queue and
// the file system: a strict update that throws in the middle of the queue, an
// update racing a queued full save, two startup loads sanitizing one legacy
// file, a stale temporary file, a temporary path that cannot be written, a
// damaged root, hostile pane widths, an external writer between two updates,
// and a reader that must never observe a half-written file.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  late File file;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('app-settings-adversary-');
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

  Future<Map<String, dynamic>> readJson() async =>
      jsonDecode(await file.readAsString()) as Map<String, dynamic>;

  group('queue failure isolation', () {
    test('a strict update that throws does not poison the queue', () async {
      await file.writeAsString(jsonEncode(const {'autoRealtime': false}));

      final first = AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );
      final failed = expectLater(
        AppSettingsStore.update(
          (current) => throw StateError('do not write'),
          strict: true,
        ),
        throwsStateError,
      );
      final third = AppSettingsStore.update(
        (current) => current.copyWith(wifiJoinMode: WifiJoinMode.manual),
        strict: true,
      );

      await first;
      await failed;
      await third;
      await AppSettingsStore.debugDrainPendingWrites();

      final json = await readJson();
      expect(json['monitorSleepWhenIdle'], isFalse);
      expect(
        json['wifiJoinMode'],
        'manual',
        reason: 'the queued writes after the throwing one still run',
      );
      expect(json['autoRealtime'], isFalse);
      expect(
        await File('${file.path}.tmp').exists(),
        isFalse,
        reason: 'a failed update must not leave its temporary file behind',
      );
    });

    test('an update reads the file written by a queued full save', () async {
      final save = AppSettingsStore.save(
        const AppSettings(autoGenerateWav: true),
        strict: true,
      );
      final update = AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );
      await Future.wait(<Future<void>>[save, update]);

      final json = await readJson();
      expect(json['autoGenerateWav'], isTrue);
      expect(
        json['monitorSleepWhenIdle'],
        isFalse,
        reason: 'the update must see the snapshot the queued save wrote',
      );
    });

    test('an external rewrite between two updates is picked up', () async {
      await file.writeAsString(jsonEncode(const {'autoRealtime': true}));
      await AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );

      await file.writeAsString(
        jsonEncode(const {'autoRealtime': false, 'audioProfile': 'far'}),
      );
      await AppSettingsStore.update(
        (current) => current.copyWith(wifiJoinMode: WifiJoinMode.manual),
        strict: true,
      );

      final json = await readJson();
      expect(json['autoRealtime'], isFalse);
      expect(json['audioProfile'], 'far');
      expect(json['wifiJoinMode'], 'manual');
    });
  });

  group('legacy migration under concurrency', () {
    test('two startup loads sanitize a legacy file once', () async {
      const raw =
          '{"speechProvider":"soniox","sonioxApiKey":"sk-legacy-secret",'
          '"autoRealtime":false}';
      await file.writeAsString(raw);

      final first = AppSettingsStore.load();
      final second = AppSettingsStore.load();
      final loaded = await Future.wait(<Future<AppSettings>>[first, second]);
      for (final settings in loaded) {
        expect(settings.autoRealtime, isFalse);
        expect(settings.audioProfile, 'shirt');
      }
      await AppSettingsStore.debugDrainPendingWrites();

      final backups = directory
          .listSync()
          .whereType<File>()
          .where((entry) => entry.path.endsWith('.legacy.bak'))
          .toList();
      expect(backups, hasLength(1));
      expect(
        await backups.single.readAsString(),
        raw,
        reason: 'the backup keeps the pre-sanitize bytes, once',
      );

      final json = await readJson();
      expect(json.containsKey('speechProvider'), isFalse);
      expect(json.containsKey('sonioxApiKey'), isFalse);
      expect(json['autoRealtime'], isFalse);
      expect(await file.readAsString(), isNot(contains('sk-legacy-secret')));
    });

    test('two queued updates survive a startup sanitize that lands after them',
        () async {
      const raw =
          '{"speechProvider":"soniox","sonioxApiKey":"sk-legacy-secret",'
          '"autoRealtime":false}';
      await file.writeAsString(raw);

      // The startup load reads first and enqueues its legacy rewrite last, so
      // both updates are already on disk when the rewrite runs.
      final load = AppSettingsStore.load();
      final first = AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );
      final second = AppSettingsStore.update(
        (current) => current.copyWith(wifiJoinMode: WifiJoinMode.manual),
        strict: true,
      );
      await Future.wait(<Future<void>>[load.then((_) {}), first, second]);
      await AppSettingsStore.debugDrainPendingWrites();

      final json = await readJson();
      expect(json['monitorSleepWhenIdle'], isFalse);
      expect(json['wifiJoinMode'], 'manual');
      expect(json['autoRealtime'], isFalse);
      expect(json.containsKey('speechProvider'), isFalse);
      expect(json.containsKey('sonioxApiKey'), isFalse);

      final backups = directory
          .listSync()
          .whereType<File>()
          .where((entry) => entry.path.endsWith('.legacy.bak'))
          .toList();
      expect(backups, hasLength(1));
      expect(await backups.single.readAsString(), raw);
    });

    test('a file carrying only new keys is not legacy for update', () async {
      await file.writeAsString(jsonEncode(const {'notifyLowBattery': false}));

      await AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );

      expect(
        await File('${file.path}.legacy.bak').exists(),
        isFalse,
        reason: 'the new keys belong to the current schema',
      );
      final json = await readJson();
      expect(json['notifyLowBattery'], isFalse);
      expect(json['monitorSleepWhenIdle'], isFalse);
    });
  });

  group('damaged files and write failures', () {
    test('an array root is backed up and replaced from the fail-closed baseline',
        () async {
      const raw = '[]';
      await file.writeAsString(raw);

      AppSettings? seen;
      await AppSettingsStore.update((current) {
        seen = current;
        return current.copyWith(monitorSleepWhenIdle: false);
      }, strict: true);

      final backup = File('${file.path}.corrupt.bak');
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsString(), raw);
      expect(
        directory
            .listSync()
            .whereType<File>()
            .where((entry) => entry.path.endsWith('.corrupt.bak')),
        hasLength(1),
      );

      expect(seen, isNotNull);
      expect(
        seen!.autoDeleteDeviceRecordings,
        isFalse,
        reason: 'mutate must receive the fail-closed baseline',
      );
      expect(seen!.autoDeleteNoticeSeen, isFalse);
      expect(
        seen!.systemNotificationsEnabled,
        isTrue,
        reason: 'a damaged file must not mute the alerts',
      );
      expect(seen!.monitorSleepWhenIdle, isTrue);

      final json = await readJson();
      expect(json['monitorSleepWhenIdle'], isFalse);
      expect(json['autoDeleteDeviceRecordings'], isFalse);
    });

    test('a stale temporary file is replaced, never appended', () async {
      const original = '{\n  "autoRealtime": false\n}';
      await file.writeAsString(original);
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString('{"autoRealtime": tr');

      await AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
        strict: true,
      );

      final json = await readJson();
      expect(json['monitorSleepWhenIdle'], isFalse);
      expect(json['autoRealtime'], isFalse);
      expect(
        await temporary.exists(),
        isFalse,
        reason: 'the atomic rename consumes the temporary path',
      );
    });

    test('an unwritable temporary path fails strict and keeps the file',
        () async {
      const original = '{\n  "autoRealtime": false\n}';
      await file.writeAsString(original);
      await Directory('${file.path}.tmp').create();

      await expectLater(
        AppSettingsStore.update(
          (current) => current.copyWith(monitorSleepWhenIdle: false),
          strict: true,
        ),
        throwsA(anything),
      );
      expect(await file.readAsString(), original);

      await AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: false),
      );
      expect(
        await file.readAsString(),
        original,
        reason: 'a non-strict failure is logged and leaves the bytes alone',
      );
    });
  });

  group('whole snapshot integrity', () {
    test('an unrelated update keeps every other key', () async {
      final seeded = <String, Object?>{
        'autoRealtime': false,
        'audioProfile': 'far',
        'autoDeleteDeviceRecordings': true,
        'autoDeleteNoticeSeen': true,
        'pendingDeviceDeletes': <int>[5, 5, -2, 9],
        'silentStart': true,
        'hideOnClose': false,
        'autoGenerateWav': true,
        'systemNotificationsEnabled': false,
        'notifyRecordingDisconnected': false,
        'notifyLowBattery': false,
        'notifyBridgeUnhealthy': false,
        'notifyTranscriptionDone': false,
        'notifyInputGuardPaused': false,
        'alertSoundEnabled': false,
        'autoRestoreDefaultInput': true,
        'monitorSleepWhenIdle': false,
        'wifiJoinMode': 'manual',
        'listPaneWidth': 360.5,
      };
      await file.writeAsString(jsonEncode(seeded));

      await AppSettingsStore.update(
        (current) => current.copyWith(listPaneWidth: 320.0),
        strict: true,
      );

      final json = await readJson();
      expect(json['listPaneWidth'], 320.0);
      const unchanged = <String, Object?>{
        'autoRealtime': false,
        'audioProfile': 'far',
        'autoDeleteDeviceRecordings': true,
        'autoDeleteNoticeSeen': true,
        'silentStart': true,
        'hideOnClose': false,
        'autoGenerateWav': true,
        'systemNotificationsEnabled': false,
        'notifyRecordingDisconnected': false,
        'notifyLowBattery': false,
        'notifyBridgeUnhealthy': false,
        'notifyTranscriptionDone': false,
        'notifyInputGuardPaused': false,
        'alertSoundEnabled': false,
        'autoRestoreDefaultInput': true,
        'monitorSleepWhenIdle': false,
        'wifiJoinMode': 'manual',
      };
      for (final entry in unchanged.entries) {
        expect(
          json[entry.key],
          entry.value,
          reason: 'an unrelated update dropped ${entry.key}',
        );
      }
      expect(
        (json['pendingDeviceDeletes'] as List<Object?>).toSet(),
        <int>{5, 9},
        reason: 'invalid and duplicate deletes are filtered, the rest kept',
      );
    });

    test('a reader never observes a half-written settings file', () async {
      await file.writeAsString(jsonEncode(const {'autoRealtime': true}));

      var keepReading = true;
      var reads = 0;
      String? invalid;
      final reader = () async {
        while (keepReading) {
          try {
            if (await file.exists()) {
              final text = await file.readAsString();
              reads += 1;
              try {
                jsonDecode(text);
              } catch (error) {
                invalid ??= '$error in: $text';
              }
            }
          } catch (error) {
            invalid ??= 'read failed: $error';
          }
        }
      }();

      for (var i = 0; i < 12; i++) {
        await AppSettingsStore.update(
          (current) => current.copyWith(listPaneWidth: 300.0 + i),
          strict: true,
        );
      }
      keepReading = false;
      await reader;

      expect(
        reads,
        greaterThan(5),
        reason: 'the reader must actually interleave with the writes',
      );
      expect(invalid, isNull);
      final json = await readJson();
      expect(json['listPaneWidth'], 311.0);
    });

    test('the pane width sentinel survives copies and hostile numbers', () {
      const original = AppSettings(listPaneWidth: 400.0);
      final untouched = original.copyWith(audioProfile: 'far');
      expect(untouched.listPaneWidth, 400.0);

      final cleared = untouched.copyWith(listPaneWidth: null);
      expect(cleared.listPaneWidth, isNull);
      expect(cleared.toJson(), isNot(contains('listPaneWidth')));
      expect(
        cleared.copyWith(autoRealtime: false).listPaneWidth,
        isNull,
        reason: 'a later copy without the argument keeps the cleared width',
      );

      for (final hostile in <num>[
        0,
        -1,
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expect(
          original.copyWith(listPaneWidth: hostile).toJson(),
          isNot(contains('listPaneWidth')),
          reason: 'listPaneWidth=$hostile must never be persisted',
        );
      }

      expect(original.copyWith(listPaneWidth: 320).listPaneWidth, 320.0);
    });
  });
}
