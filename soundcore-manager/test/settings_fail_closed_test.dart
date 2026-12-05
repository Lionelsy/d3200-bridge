import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// R9 settings design: when the file cannot be parsed or read, its bytes are
/// copied to this sibling path (best effort) so the failure stays diagnosable.
const String _corruptBackupSuffix = '.corrupt.bak';

/// Sibling path written only when legacy keys are stripped from a *valid*
/// file. A failed load must never reach that migration path.
const String _legacyBackupSuffix = '.legacy.bak';

/// The backup copy is "best effort", so poll briefly instead of assuming the
/// implementation wrote it before [AppSettingsStore.load] resolved. The one
/// second ceiling only costs time when the backup never appears at all.
Future<File?> _waitForFile(String path) async {
  final candidate = File(path);
  final deadline = DateTime.now().add(const Duration(seconds: 1));
  while (true) {
    if (await candidate.exists()) return candidate;
    if (!DateTime.now().isBefore(deadline)) return null;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppSettings.fromJson auto-delete', () {
    test('defaults to enabled only when the key is absent', () {
      expect(AppSettings.fromJson(const {}).autoDeleteDeviceRecordings, isTrue);
      expect(
        AppSettings.fromJson(const {
          'autoRealtime': false,
        }).autoDeleteDeviceRecordings,
        isTrue,
        reason: 'an unrelated setting must not change the auto-delete default',
      );
    });

    test('honours an explicit boolean value', () {
      expect(
        AppSettings.fromJson(const {
          'autoDeleteDeviceRecordings': true,
        }).autoDeleteDeviceRecordings,
        isTrue,
      );
      expect(
        AppSettings.fromJson(const {
          'autoDeleteDeviceRecordings': false,
        }).autoDeleteDeviceRecordings,
        isFalse,
      );
    });

    test('treats any non-boolean value as disabled', () {
      // A hand-edited or corrupted file may carry "true", 1 or null. Only the
      // JSON boolean true may arm automatic device deletion.
      for (final value in <Object?>[
        'true',
        'false',
        1,
        0,
        null,
        <String, dynamic>{},
      ]) {
        expect(
          AppSettings.fromJson({
            'autoDeleteDeviceRecordings': value,
          }).autoDeleteDeviceRecordings,
          isFalse,
          reason: 'value "$value" must not enable device deletion',
        );
      }
    });

    test('the notice flag is fail-closed in the opposite direction', () {
      // B12: hiding a disclosure is not destructive, so a missing/legacy value
      // must keep the notice eligible rather than assume it was seen.
      expect(AppSettings.fromJson(const {}).autoDeleteNoticeSeen, isFalse);
      expect(
        AppSettings.fromJson(const {
          'autoDeleteDeviceRecordings': true,
        }).autoDeleteNoticeSeen,
        isFalse,
      );
      for (final value in <Object?>[
        false,
        'true',
        1,
        0,
        null,
        <String, dynamic>{},
      ]) {
        expect(
          AppSettings.fromJson({
            'autoDeleteNoticeSeen': value,
          }).autoDeleteNoticeSeen,
          isFalse,
          reason: 'value "$value" must not hide the one-time notice',
        );
      }
    });
  });

  group('AppSettingsStore.load fail-closed', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp(
        'settings-fail-closed-',
      );
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    test('a missing file keeps the documented defaults', () async {
      // Only a genuinely absent file may use the destructive default. This
      // guards against over-correcting fail-closed into "always disabled".
      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteDeviceRecordings, isTrue);
      expect(loaded.autoRealtime, isTrue);
      expect(loaded.audioProfile, 'shirt');
      expect(
        loaded.autoDeleteNoticeSeen,
        isFalse,
        reason: 'a new install has not dismissed the disclosure',
      );
      expect(loaded.pendingDeviceDeletes, isEmpty);
    });

    test('a truncated file never counts as "notice seen"', () async {
      // Even a `true` inside a damaged file must not hide the disclosure: the
      // whole file is untrusted, so the UI would otherwise show the delete
      // setting with no explanation.
      const raw =
          '{"autoDeleteDeviceRecordings":true,"autoDeleteNoticeSeen":true,';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteDeviceRecordings, isFalse);
      expect(loaded.autoDeleteNoticeSeen, isFalse);
      expect(
        await file.readAsString(),
        raw,
        reason: 'a failed load must leave the damaged bytes untouched',
      );
      final backup = await _waitForFile('${file.path}$_corruptBackupSuffix');
      expect(backup, isNotNull);
      expect(
        await File('${file.path}$_legacyBackupSuffix').exists(),
        isFalse,
        reason: 'a failed parse must not run the legacy migration',
      );
    });

    test('a truncated file fails closed and keeps the damaged bytes', () async {
      const raw = '{"autoDeleteDeviceRecordings":true,"autoRealtime":false,';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(
        loaded.autoDeleteDeviceRecordings,
        isFalse,
        reason: 'an unparsable file must never arm automatic device deletion',
      );
      expect(loaded.pendingDeviceDeletes, isEmpty);
      expect(
        await file.readAsString(),
        raw,
        reason: 'a failed load must not rewrite the damaged file',
      );

      final backup = await _waitForFile('${file.path}$_corruptBackupSuffix');
      expect(
        backup,
        isNotNull,
        reason: 'the damaged bytes must be copied aside for diagnosis',
      );
      expect(await backup!.readAsString(), raw);
      expect(
        await File('${file.path}$_legacyBackupSuffix').exists(),
        isFalse,
        reason: 'a failed parse must not run the legacy migration',
      );
    });

    test('a non-object JSON root fails closed', () async {
      const raw = '[{"autoDeleteDeviceRecordings":true}]';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(
        loaded.autoDeleteDeviceRecordings,
        isFalse,
        reason: 'a JSON list is not a settings map and cannot be trusted',
      );
      expect(
        loaded.autoDeleteNoticeSeen,
        isFalse,
        reason: 'an untrusted file must not hide the disclosure either',
      );
      expect(await file.readAsString(), raw);

      final backup = await _waitForFile('${file.path}$_corruptBackupSuffix');
      expect(backup, isNotNull);
      expect(await backup!.readAsString(), raw);
    });

    test('an empty file fails closed', () async {
      await file.writeAsString('');

      final loaded = await AppSettingsStore.load();

      expect(
        loaded.autoDeleteDeviceRecordings,
        isFalse,
        reason: 'a zero-byte file is a truncated write, not a valid default',
      );
      expect(loaded.autoDeleteNoticeSeen, isFalse);
      expect(await file.readAsString(), isEmpty);
    });

    test('a directory at the settings path fails closed', () async {
      // File.exists() is false for a directory, so a load that only checks
      // exists() treats this as "missing" and returns the destructive default.
      final settingsDirectory = Directory(
        '${directory.path}/app_settings.json',
      );
      await settingsDirectory.create();
      AppSettingsStore.debugFileOverride = File(settingsDirectory.path);

      final loaded = await AppSettingsStore.load();

      expect(
        loaded.autoDeleteDeviceRecordings,
        isFalse,
        reason:
            'only a regular file may hold settings; a directory is not '
            '"missing settings"',
      );
      expect(loaded.autoDeleteNoticeSeen, isFalse);
      expect(
        await FileSystemEntity.isDirectory(settingsDirectory.path),
        isTrue,
        reason: 'load must not delete or replace the directory',
      );
    });

    test('undecodable bytes fail closed and are kept for diagnosis', () async {
      // Deterministic stand-in for an unreadable file. `readAsString()` throws
      // for bytes that are not valid UTF-8 on every platform, including when
      // the test runner is root. The previous chmod 000 variant could not
      // reproduce the condition under a privileged runner and called
      // markTestSkipped — and flutter test still prints "All tests passed!"
      // for a run that skipped a test, so the failure could go unnoticed.
      final raw = <int>[0x7b, 0xff, 0xfe, 0x7d];
      await file.writeAsBytes(raw);

      final loaded = await AppSettingsStore.load();

      expect(
        loaded.autoDeleteDeviceRecordings,
        isFalse,
        reason:
            'a file that cannot be read must not fall back to the '
            'destructive default',
      );
      expect(
        await file.readAsBytes(),
        raw,
        reason: 'a failed read must leave the file untouched',
      );
      expect(
        loaded.autoDeleteNoticeSeen,
        isFalse,
        reason: 'unreadable bytes cannot prove the notice was dismissed',
      );

      final backup = await _waitForFile('${file.path}$_corruptBackupSuffix');
      expect(
        backup,
        isNotNull,
        reason: 'the unreadable bytes must be copied aside for diagnosis',
      );
      expect(await backup!.readAsBytes(), raw);
    });

    test('a failed load does not migrate legacy keys away', () async {
      // The raw bytes contain a legacy secret, but the file is truncated.
      // Rewriting it would destroy the evidence the backup exists to keep.
      const raw =
          '{"sonioxApiKey":"sk-still-on-disk",'
          '"autoDeleteDeviceRecordings":true,';
      await file.writeAsString(raw);

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteDeviceRecordings, isFalse);
      expect(
        await File('${file.path}$_legacyBackupSuffix').exists(),
        isFalse,
        reason: 'a failed parse must not run the legacy migration',
      );
      expect(
        await file.readAsString(),
        raw,
        reason: 'the unparsable file must stay byte-identical for recovery',
      );
    });

    test('a valid file without the key keeps auto-delete enabled', () async {
      await file.writeAsString(
        jsonEncode(const {'autoRealtime': false, 'audioProfile': 'close'}),
      );

      final loaded = await AppSettingsStore.load();

      expect(
        loaded.autoDeleteDeviceRecordings,
        isTrue,
        reason: 'settings written before the flag existed keep the default',
      );
      expect(
        loaded.autoDeleteNoticeSeen,
        isFalse,
        reason: 'an upgraded install sees the notice once',
      );
      expect(loaded.autoRealtime, isFalse);
      expect(loaded.audioProfile, 'close');
      expect(
        await File('${file.path}$_legacyBackupSuffix').exists(),
        isFalse,
        reason: 'a file with only known keys is not a legacy file',
      );
    });

    test('an explicit true setting is honoured', () async {
      await file.writeAsString(
        jsonEncode(const {'autoDeleteDeviceRecordings': true}),
      );

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteDeviceRecordings, isTrue);
      final rewritten =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(rewritten['autoDeleteDeviceRecordings'], isTrue);
    });

    test('sanitizing legacy keys keeps an explicit false choice', () async {
      await file.writeAsString(
        jsonEncode(const {
          'speechProvider': 'soniox',
          'sonioxApiKey': 'sk-legacy-secret',
          'autoRealtime': false,
          'audioProfile': 'far',
          'autoDeleteDeviceRecordings': false,
        }),
      );

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteDeviceRecordings, isFalse);
      final rewritten =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(rewritten.keys.toSet(), {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
      });
      expect(
        rewritten['autoDeleteDeviceRecordings'],
        isFalse,
        reason: 'stripping legacy keys must not flip auto-delete back on',
      );
      expect(await File('${file.path}$_legacyBackupSuffix').exists(), isTrue);
    });

    test('sanitizing legacy keys preserves a dismissed notice', () async {
      // B12 migration: dropping unknown STT keys must not drop the new
      // disclosure flag, otherwise the notice would reappear after an upgrade.
      await file.writeAsString(
        jsonEncode(const {
          'speechProvider': 'soniox',
          'sonioxApiKey': 'sk-legacy-secret',
          'autoRealtime': false,
          'autoDeleteDeviceRecordings': true,
          'autoDeleteNoticeSeen': true,
        }),
      );

      final loaded = await AppSettingsStore.load();

      expect(loaded.autoDeleteNoticeSeen, isTrue);
      expect(loaded.autoDeleteDeviceRecordings, isTrue);
      final rewritten =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(rewritten.keys.toSet(), {
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
        'autoDeleteNoticeSeen',
      });
      expect(rewritten['autoDeleteNoticeSeen'], isTrue);
      expect(await file.readAsString(), isNot(contains('sk-legacy-secret')));
    });
  });
}
