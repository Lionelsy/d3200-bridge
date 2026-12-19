// Error paths of the settings store that must never block startup.
//
// The happy-path migration suite covers the normal backup + rewrite flow.
// These cases pin what happens when the backup/rewrite itself fails:
//   * a corrupt file whose `.corrupt.bak` copy fails still loads fail-closed
//     and keeps the damaged bytes untouched;
//   * a legacy-key file whose `.legacy.bak` copy fails is still sanitized to
//     the allowed keys, and the failed backup path is left intact;
//   * a legacy-key file whose atomic rewrite fails still returns the parsed
//     settings and keeps both the original file and its backup;
//   * `SettingsApplyResult` constructors keep their documented defaults.
//
// Each test points `AppSettingsStore.debugFileOverride` at a private temp file
// and never touches the real settings location.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  late File file;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('settings-error-paths-');
    file = File('${directory.path}/app_settings.json');
    AppSettingsStore.debugFileOverride = file;
  });

  tearDown(() async {
    AppSettingsStore.debugFileOverride = null;
    await AppSettingsStore.debugDrainPendingWrites();
    try {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } catch (_) {}
  });

  test('a failed corrupt backup still loads fail-closed and keeps the bytes', () async {
    final original = Uint8List.fromList('{not valid json'.codeUnits);
    await file.writeAsBytes(original, flush: true);
    // `File.exists()` is false for a directory, so the backup copy is attempted
    // and fails; the loader must still return the fail-closed defaults.
    final backupPath = '${file.path}.corrupt.bak';
    await Directory(backupPath).create();

    final settings = await AppSettingsStore.load();

    expect(settings.autoDeleteDeviceRecordings, isFalse);
    expect(settings.autoDeleteNoticeSeen, isFalse);
    expect(
      file.readAsBytesSync(),
      original,
      reason: 'a failed backup must not rewrite the damaged file',
    );
    expect(
      FileSystemEntity.isDirectorySync(backupPath),
      isTrue,
      reason: 'the pre-existing directory at the backup path is untouched',
    );
  });

  test('a failed legacy backup still sanitizes the file to the allowed keys', () async {
    const raw =
        '{"speechProvider":"soniox","sonioxApiKey":"sk-synthetic-legacy",'
        '"autoRealtime":false}';
    await file.writeAsString(raw, flush: true);
    final backupPath = '${file.path}.legacy.bak';
    await Directory(backupPath).create();

    final settings = await AppSettingsStore.load();
    await AppSettingsStore.debugDrainPendingWrites();

    expect(settings.autoRealtime, isFalse);
    expect(settings.audioProfile, 'shirt');
    final decoded =
        jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    expect(decoded.containsKey('sonioxApiKey'), isFalse);
    expect(decoded.containsKey('speechProvider'), isFalse);
    expect(decoded['autoRealtime'], isFalse);
    expect(
      FileSystemEntity.isDirectorySync(backupPath),
      isTrue,
      reason: 'the failed backup path must not be replaced by a file',
    );
  });

  test('a failed legacy rewrite still returns the parsed settings and keeps '
      'the original and backup', () async {
    const raw =
        '{"speechProvider":"soniox","sonioxApiKey":"sk-synthetic-legacy",'
        '"autoRealtime":false}';
    await file.writeAsString(raw, flush: true);
    final backup = File('${file.path}.legacy.bak');
    // A directory at the atomic temp path makes the rewrite fail after the
    // legacy backup copy already succeeded.
    await Directory('${file.path}.tmp').create();

    final settings = await AppSettingsStore.load();
    await AppSettingsStore.debugDrainPendingWrites();

    expect(settings.autoRealtime, isFalse);
    expect(settings.audioProfile, 'shirt');
    expect(
      await file.readAsString(),
      raw,
      reason: 'a failed atomic rewrite must never touch the legacy file',
    );
    expect(
      await backup.exists(),
      isTrue,
      reason: 'the legacy backup is written before the rewrite is attempted',
    );
    expect(await backup.readAsString(), raw);
    expect(FileSystemEntity.isDirectorySync('${file.path}.tmp'), isTrue);
  });

  test('SettingsApplyResult constructors keep their documented values', () {
    const direct = SettingsApplyResult(ok: false, message: 'x');
    expect(direct.ok, isFalse);
    expect(direct.message, 'x');

    const successDefault = SettingsApplyResult.success();
    expect(successDefault.ok, isTrue);
    expect(successDefault.message, '已保存');

    const successCustom = SettingsApplyResult.success('自定义');
    expect(successCustom.ok, isTrue);
    expect(successCustom.message, '自定义');

    const failure = SettingsApplyResult.failure('失败');
    expect(failure.ok, isFalse);
    expect(failure.message, '失败');
  });
}
