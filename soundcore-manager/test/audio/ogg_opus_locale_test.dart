// OggOpus playback/export errors: localized StateError snapshots in zh/en,
// locale-neutral format detection, and no mutation when a playable is refused.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

Future<StateError> _capture(Future<Object?> Function() action) async {
  try {
    await action();
  } on StateError catch (error) {
    return error;
  }
  fail('expected a StateError');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  late Directory dir;
  late String missingPath;
  late File emptyOpus;
  late File emptyRawBin;
  late String wavPath;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('ogg_opus_locale_');
    missingPath = p.join(dir.path, '200.opus');
    emptyOpus = File(p.join(dir.path, '201.opus'))..writeAsBytesSync(const []);
    emptyRawBin = File(p.join(dir.path, '202.opus.bin'))
      ..writeAsBytesSync(const []);
    wavPath = p.join(dir.path, '203.wav');
    File(wavPath).writeAsBytesSync(<int>[
      ...'RIFF'.codeUnits,
      0,
      0,
      0,
      0,
      ...'WAVE'.codeUnits,
      ...List<int>.filled(32, 0),
    ]);
  });

  tearDownAll(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh playback and export errors keep legacy bytes and StateError type',
      () async {
    final missing = await _capture(() => OggOpus.ensurePlayable(missingPath));
    expect(missing.message, '文件不存在：$missingPath');
    final encrypted = await _capture(
      () => OggOpus.ensurePlayable(emptyRawBin.path),
    );
    expect(encrypted.message, '加密未解密，不可播放');
    final empty = await _capture(() => OggOpus.ensurePlayable(emptyOpus.path));
    expect(empty.message, '文件为空');
    final noData = await _capture(
      () async => OggOpus.muxRawFrames(Uint8List(0)),
    );
    expect(noData.message, '无音频数据');
    final exportMissing = await _capture(
      () => OggOpus.writePlayableTo(missingPath, p.join(dir.path, 'out.ogg')),
    );
    expect(exportMissing.message, '文件不存在：$missingPath');
  });

  test('en playback and export errors follow the generated catalog', () async {
    AppL10n.apply(const Locale('en'));
    final missing = await _capture(() => OggOpus.ensurePlayable(missingPath));
    expect(missing.message, en.audioErrorFileMissing(missingPath));
    expect(missing.message, 'File not found: $missingPath');
    final encrypted = await _capture(
      () => OggOpus.ensurePlayable(emptyRawBin.path),
    );
    expect(encrypted.message, en.recordingRowNotDecrypted);
    expect(encrypted.message, isNot('加密未解密，不可播放'));
    final empty = await _capture(() => OggOpus.ensurePlayable(emptyOpus.path));
    expect(empty.message, en.audioErrorEmptyFile);
    final noData = await _capture(
      () async => OggOpus.muxRawFrames(Uint8List(0)),
    );
    expect(noData.message, en.audioErrorNoAudioData);
    final exportMissing = await _capture(
      () => OggOpus.writePlayableTo(missingPath, p.join(dir.path, 'out.ogg')),
    );
    expect(exportMissing.message, en.audioErrorFileMissing(missingPath));
    final exportEncrypted = await _capture(
      () => OggOpus.writePlayableTo(
        emptyRawBin.path,
        p.join(dir.path, 'out.ogg'),
      ),
    );
    expect(exportEncrypted.message, en.errorEncryptedFileCannotExport);
    for (final value in <String>[
      missing.message,
      encrypted.message,
      empty.message,
      noData.message,
      exportMissing.message,
      exportEncrypted.message,
    ]) {
      expect(_cjk.hasMatch(value), isFalse, reason: value);
    }
  });

  test('an error snapshot keeps its language after a locale switch', () async {
    final zhError = await _capture(() => OggOpus.ensurePlayable(missingPath));
    AppL10n.apply(const Locale('en'));
    expect(zhError.message, zh.audioErrorFileMissing(missingPath));
    expect(zhError.message, isNot(en.audioErrorFileMissing(missingPath)));
    final enError = await _capture(() => OggOpus.ensurePlayable(missingPath));
    expect(enError.message, en.audioErrorFileMissing(missingPath));
  });

  test('format detection and playable passthrough are locale independent',
      () async {
    expect(OggOpus.isWav(File(wavPath).readAsBytesSync()), isTrue);
    expect(await OggOpus.ensurePlayable(wavPath), wavPath);
    AppL10n.apply(const Locale('en'));
    expect(await OggOpus.ensurePlayable(wavPath), wavPath);
    expect(OggOpus.isOgg('OggS'.codeUnits), isTrue);
    expect(OggOpus.isWav('RIFF'.codeUnits), isFalse);
  });
}
