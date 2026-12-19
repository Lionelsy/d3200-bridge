// Local-export contract: every audio file handed to another app must be
// playable, and the transcript sidecar must share its stem.
//
// A device recording is stored as a bare `.opus` frame stream (no Ogg
// container). `saveLocalCopies` and `prepareLocalSharePaths` must mux it into
// `<stem>.ogg` instead of copying the raw frames, must refuse the still
// encrypted `.opus.bin` outright, and must write `<stem>.txt` beside it.
// Sharing is all-or-nothing; saving reports per-item failures and continues.

import 'dart:io';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;

RecorderController _controller() {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: _SilentBle(),
  );
  addTearDown(controller.dispose);
  return controller;
}

List<String> _fileNames(Directory dir) {
  if (!dir.existsSync()) return const [];
  return dir
      .listSync(followLinks: false)
      .whereType<File>()
      .map((file) => p.basename(file.path))
      .toList()
    ..sort();
}

Directory _freshDestination(String name) {
  final dir = Directory(p.join(_root.root.path, name));
  if (dir.existsSync()) dir.deleteSync(recursive: true);
  return dir;
}

Future<Directory> _freshShareDir() async {
  final dir = await appTestShareDir();
  if (await dir.exists()) await dir.delete(recursive: true);
  return dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('local_export_playable_');
    _exports = _root.exportsDir;
    AppSettingsStore.debugFileOverride = File(
      p.join(_root.root.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    if (await _exports.exists()) await _exports.delete(recursive: true);
    await _exports.create(recursive: true);
  });

  // ── saveLocalCopies ────────────────────────────────────────────────
  group('saveLocalCopies', () {
    test('muxes a bare .opus into <stem>.ogg and pairs the .txt', () async {
      const stem = '1783_周会';
      final source = File(p.join(_exports.path, '$stem.opus'))
        ..writeAsBytesSync(opusPayload(3));
      final raw = source.readAsBytesSync();
      final c = _controller();
      c.transcriptsByPath[source.path] = '说话人 1：你好 <end> 第二行';
      final destination = _freshDestination('save_opus');

      final result = await c.saveLocalCopies([source.path], destination.path);

      expect(result.audios, 1);
      expect(result.transcripts, 1);
      expect(result.failed, isEmpty);

      final ogg = File(p.join(destination.path, '$stem.ogg'));
      final text = File(p.join(destination.path, '$stem.txt'));
      expect(ogg.existsSync(), isTrue, reason: 'a playable .ogg is required');
      expect(text.existsSync(), isTrue);
      expect(
        OggOpus.isOgg(ogg.readAsBytesSync()),
        isTrue,
        reason: 'the copy must start with an OggS page, not raw frames',
      );
      // Byte-for-byte the canonical mux, so a "copy the source" fallback or a
      // second, divergent mux implementation would be caught.
      expect(ogg.readAsBytesSync(), equals(OggOpus.muxRawFrames(raw)));
      expect(text.readAsStringSync(), '说话人 1：你好\n第二行');
      expect(
        _fileNames(destination).where((name) => name.endsWith('.opus')),
        isEmpty,
        reason: 'a raw Opus stream is not playable outside the app',
      );
      expect(
        _fileNames(destination).where((name) => name.endsWith('.tmp')),
        isEmpty,
      );
    });

    test('refuses .opus.bin without producing an .ogg or a .txt', () async {
      const stem = '1784_加密';
      final source = File(p.join(_exports.path, '$stem.opus.bin'))
        ..writeAsBytesSync(opusPayload(2));
      final c = _controller();
      c.transcriptsByPath[source.path] = '不应该被写出';
      final destination = _freshDestination('save_bin');

      final result = await c.saveLocalCopies([source.path], destination.path);

      expect(result.audios, 0);
      expect(result.transcripts, 0);
      expect(result.failed.single, contains('加密文件无法导出'));
      expect(
        _fileNames(destination),
        isEmpty,
        reason: 'ciphertext must not be muxed into a fake .ogg',
      );
      expect(c.errorMessage, contains('加密文件无法导出'));
    });

    test('a mixed batch saves what it can and reports the encrypted item', () async {
      const goodStem = '1785_会议';
      const binStem = '1786_加密';
      final good = File(p.join(_exports.path, '$goodStem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final bin = File(p.join(_exports.path, '$binStem.opus.bin'))
        ..writeAsBytesSync(opusPayload(2));
      final c = _controller();
      c.transcriptsByPath[good.path] = '你好';
      final destination = _freshDestination('save_mixed');

      final result = await c.saveLocalCopies(
        [good.path, bin.path],
        destination.path,
      );

      expect(result.audios, 1);
      expect(result.transcripts, 1);
      expect(result.failed.single, contains('$binStem.opus.bin'));
      expect(result.failed.single, contains('加密文件无法导出'));
      expect(
        _fileNames(destination),
        unorderedEquals(['$goodStem.ogg', '$goodStem.txt']),
      );
    });

    test('copies a WAV unchanged and keeps the same stem for the .txt', () async {
      const stem = '1787_备忘';
      final source = File(p.join(_exports.path, '$stem.wav'))
        ..writeAsBytesSync(wavForOpus(opusFrameBytes));
      final c = _controller();
      c.transcriptsByPath[source.path] = '只有一行';
      final destination = _freshDestination('save_wav');

      final result = await c.saveLocalCopies([source.path], destination.path);

      expect(result.audios, 1);
      expect(result.transcripts, 1);
      expect(result.failed, isEmpty);
      expect(
        File(p.join(destination.path, '$stem.wav')).readAsBytesSync(),
        equals(source.readAsBytesSync()),
        reason: 'an already playable WAV is copied, never re-encoded',
      );
      expect(
        File(p.join(destination.path, '$stem.txt')).readAsStringSync(),
        '只有一行',
      );
    });
  });

  // ── prepareLocalSharePaths ─────────────────────────────────────────
  group('prepareLocalSharePaths', () {
    test('shares a muxed <stem>.ogg plus its transcript', () async {
      const stem = '1791_分享';
      final source = File(p.join(_exports.path, '$stem.opus'))
        ..writeAsBytesSync(opusPayload(4));
      final raw = source.readAsBytesSync();
      final c = _controller();
      c.transcriptsByPath[source.path] = '转写内容';
      final shareDir = await _freshShareDir();

      final paths = await c.prepareLocalSharePaths([source.path]);

      final oggPath = p.join(shareDir.path, '$stem.ogg');
      final textPath = p.join(shareDir.path, '$stem.txt');
      expect(paths, [oggPath, textPath]);
      expect(
        paths.where((path) => path.endsWith('.opus')),
        isEmpty,
        reason: 'the share sheet must never receive a raw frame stream',
      );
      expect(OggOpus.isOgg(File(oggPath).readAsBytesSync()), isTrue);
      expect(File(oggPath).readAsBytesSync(), equals(OggOpus.muxRawFrames(raw)));
      expect(File(textPath).readAsStringSync(), '转写内容');
      expect(
        _fileNames(shareDir),
        unorderedEquals(['$stem.ogg', '$stem.txt']),
      );
    });

    test('refuses a .opus.bin and shares nothing', () async {
      const stem = '1792_加密';
      final source = File(p.join(_exports.path, '$stem.opus.bin'))
        ..writeAsBytesSync(opusPayload(2));
      final c = _controller();
      final shareDir = await _freshShareDir();

      LocalSharePreparationException? error;
      try {
        await c.prepareLocalSharePaths([source.path]);
      } on LocalSharePreparationException catch (e) {
        error = e;
      }

      expect(error, isNotNull, reason: 'ciphertext must abort the share');
      expect(error!.failed.single, contains('加密文件无法导出'));
      expect(_fileNames(shareDir), isEmpty);
    });

    test('a mixed selection is all-or-nothing for the generated audio', () async {
      const goodStem = '1793_会议';
      const binStem = '1794_加密';
      final good = File(p.join(_exports.path, '$goodStem.opus'))
        ..writeAsBytesSync(opusPayload(3));
      final bin = File(p.join(_exports.path, '$binStem.opus.bin'))
        ..writeAsBytesSync(opusPayload(2));
      final c = _controller();
      c.transcriptsByPath[good.path] = '转写内容';
      final shareDir = await _freshShareDir();

      LocalSharePreparationException? error;
      try {
        await c.prepareLocalSharePaths([good.path, bin.path]);
      } on LocalSharePreparationException catch (e) {
        error = e;
      }

      expect(error, isNotNull);
      expect(error!.failed.single, contains('加密文件无法导出'));
      final names = _fileNames(shareDir);
      expect(
        names.where((name) => name.endsWith('.ogg')),
        isEmpty,
        reason: 'a failed batch must not leave a playable half behind',
      );
      expect(
        names.where(
          (name) => name.endsWith('.opus') || name.endsWith('.opus.bin'),
        ),
        isEmpty,
        reason: 'neither raw frames nor ciphertext may be shared',
      );
    });

    test('a WAV keeps its own path and gets a same-stem .txt', () async {
      const stem = '1795_备忘';
      final source = File(p.join(_exports.path, '$stem.wav'))
        ..writeAsBytesSync(wavForOpus(opusFrameBytes));
      final c = _controller();
      c.transcriptsByPath[source.path] = '你好';
      final shareDir = await _freshShareDir();

      final paths = await c.prepareLocalSharePaths([source.path]);

      expect(paths, [source.path, p.join(shareDir.path, '$stem.txt')]);
      expect(File(paths.last).readAsStringSync(), '你好');
      expect(_fileNames(shareDir), ['$stem.txt']);
    });
  });
}

class _SilentBle extends BleService {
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
}
