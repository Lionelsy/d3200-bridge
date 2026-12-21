// Conversion and export StateErrors follow the active locale while keeping
// StateError type, placeholders and reused catalog keys.

import 'dart:io';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/audio/opus_wave.dart';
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
  late File emptyOpus;
  late File oggOpus;
  late File unsupported;
  late String missingOpus;
  late String missingSource;
  late String encryptedRaw;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('audio_errors_locale_');
    emptyOpus = File(p.join(dir.path, '100.opus'))..writeAsBytesSync(const []);
    oggOpus = File(p.join(dir.path, '101.opus'))
      ..writeAsBytesSync(<int>[
        ...'OggS'.codeUnits,
        ...List<int>.filled(20, 0),
      ]);
    unsupported = File(p.join(dir.path, '102.mp3'))
      ..writeAsBytesSync(List<int>.filled(64, 7));
    missingOpus = p.join(dir.path, 'missing.opus');
    missingSource = p.join(dir.path, 'missing-source.opus');
    encryptedRaw = p.join(dir.path, '103.opus.bin');
  });

  tearDownAll(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh StateError copy keeps the legacy bytes and placeholders', () async {
    final missing = await _capture(
      () => OpusWave.convertRawFile(missingOpus),
    );
    expect(missing.message, '文件不存在：$missingOpus');
    expect(missing.message, zh.audioErrorFileMissing(missingOpus));

    expect(
      (await _capture(() => OpusWave.convertRawFile(encryptedRaw))).message,
      '加密的原始文件无法转换',
    );
    expect(
      (await _capture(() => OpusWave.convertRawFile(emptyOpus.path))).message,
      '文件为空',
    );
    expect(
      (await _capture(() => OpusWave.convertRawFile(oggOpus.path))).message,
      '需要原始 Opus 帧',
    );
    expect(
      (await _capture(
        () => OggOpus.writePlayableTo(encryptedRaw, p.join(dir.path, 'out')),
      ))
          .message,
      '加密文件无法导出',
    );
    expect(
      (await _capture(
        () => OggOpus.writePlayableTo(missingSource, p.join(dir.path, 'out')),
      ))
          .message,
      '文件不存在：$missingSource',
    );
    expect(
      (await _capture(
        () => OggOpus.writePlayableTo(emptyOpus.path, p.join(dir.path, 'out')),
      ))
          .message,
      '文件为空',
    );
    expect(
      (await _capture(
        () => OggOpus.writePlayableTo(unsupported.path, p.join(dir.path, 'out')),
      ))
          .message,
      '不支持的文件格式',
    );
  });

  test('en StateError copy uses generated en values and no CJK', () async {
    AppL10n.apply(const Locale('en'));

    final missingWave = await _capture(
      () => OpusWave.convertRawFile(missingOpus),
    );
    expect(missingWave.message, en.audioErrorFileMissing(missingOpus));
    expect(missingWave.message, 'File not found: $missingOpus');
    final missingExport = await _capture(
      () => OggOpus.writePlayableTo(missingSource, p.join(dir.path, 'out')),
    );
    expect(missingExport.message, en.audioErrorFileMissing(missingSource));

    final values = <String>[];
    values.add(
      (await _capture(() => OpusWave.convertRawFile(encryptedRaw))).message,
    );
    values.add(
      (await _capture(() => OpusWave.convertRawFile(emptyOpus.path))).message,
    );
    values.add(
      (await _capture(() => OpusWave.convertRawFile(oggOpus.path))).message,
    );
    values.add(
      (await _capture(
        () => OggOpus.writePlayableTo(encryptedRaw, p.join(dir.path, 'out')),
      ))
          .message,
    );
    values.add(
      (await _capture(
        () => OggOpus.writePlayableTo(emptyOpus.path, p.join(dir.path, 'out')),
      ))
          .message,
    );
    values.add(
      (await _capture(
        () => OggOpus.writePlayableTo(unsupported.path, p.join(dir.path, 'out')),
      ))
          .message,
    );
    expect(
      values,
      [
        en.audioErrorRawEncrypted,
        en.audioErrorEmptyFile,
        en.asrLocalRawOpusRequired,
        en.errorEncryptedFileCannotExport,
        en.audioErrorEmptyFile,
        en.asrLocalUnsupportedFormat,
      ],
    );
    for (final value in values) {
      expect(_cjk.hasMatch(value), isFalse, reason: value);
    }
    expect(values.first, isNot('加密的原始文件无法转换'));
    expect(values.last, 'Unsupported file format');
  });
}
