// Loading the local catalogue is a directory scan, not a repair pass:
//
//   1. it never pre-generates `.wav` from a raw `.opus` (the injected
//      converter must not be called);
//   2. an existing `.wav` still wins the one-row collapse and is not rewritten;
//   3. a `.opus.bin` row stays visible for delete/diagnosis but gets neither a
//      WAV nor a duration;
//   4. a cleaned WAV's marker still restores its label on the canonical Opus.
//
// 自动 WAV 只在 `autoGenerateWav` 打开时属于 finalize / pull / Wi-Fi；
// 显式导出由 `exportLocalAsWav` 触发；加载目录仍然从不转码。
// 第一条用例刻意在该开关打开时运行，避免默认关闭顺手挡住误触发的转码。
// The controller runs against an isolated app root; the converter injection
// makes any accidental background conversion fail loudly.

import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/state/wav_cleanup_marker_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _settingsDir;
late Directory _exports;

RecorderController _controller({
  Future<String> Function(String path)? wavConverter,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: _SilentBle(),
    wavConverter: wavConverter,
  );
  addTearDown(controller.dispose);
  return controller;
}

/// Fails loudly if catalogue loading reaches the converter.
Future<String> Function(String path) _forbiddenConverter(List<String> calls) {
  return (path) async {
    calls.add(path);
    throw StateError('catalogue loading must not convert $path');
  };
}

Future<void> _until(
  bool Function() done, {
  required String reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail(reason);
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Lets any unawaited catalogue work reach its cleanup (`finally` / catch).
Future<void> _settle([int milliseconds = 80]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('background_catalog_conversion_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'background_catalog_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _exports = _root.exportsDir;
    if (await _exports.exists()) await _exports.delete(recursive: true);
    await _exports.create(recursive: true);
  });

  test('loading the catalogue never pre-generates a WAV', () async {
    const fileId = 1783917061;
    final opusPath = p.join(_exports.path, '$fileId.opus');
    File(opusPath).writeAsBytesSync(opusPayload(2));
    final calls = <String>[];
    // With 「同时保留 WAV 副本」 enabled the automatic conversion gate is open,
    // so an accidental conversion during the scan would reach the injected
    // converter instead of being masked by the default-off setting.
    final c = _controller(wavConverter: _forbiddenConverter(calls))
      ..autoGenerateWav = true
      ..errorMessage = '连接已断开'
      ..statusMessage = '空闲';
    expect(c.autoGenerateWav, isTrue);

    await c.refreshLocalFiles();
    await _settle();

    expect(calls, isEmpty, reason: 'a scan is not a conversion trigger');
    expect(c.exportedPaths, [opusPath]);
    expect(File(p.join(_exports.path, '$fileId.wav')).existsSync(), isFalse);
    expect(
      File(p.join(_exports.path, '$fileId.wav.part')).existsSync(),
      isFalse,
    );
    expect(
      c.errorMessage,
      '连接已断开',
      reason: 'a scan must not invent user-facing error copy',
    );
    expect(c.statusMessage, '空闲');
    expect(c.localLibraryLoaded, isTrue);
    expect(c.localLibraryLoadFailed, isFalse);

    // A second refresh only re-scans; it neither converts nor retries.
    await c.refreshLocalFiles();
    await _settle();
    expect(calls, isEmpty);
    expect(c.exportedPaths, [opusPath]);

    // Playback metadata does not need a WAV: the raw frame stream estimates
    // two 20 ms frames.
    await _until(
      () => c.localDurationForPath(opusPath) != null,
      reason: 'the raw Opus duration was never loaded',
    );
    expect(
      c.localDurationForPath(opusPath),
      const Duration(milliseconds: 40),
    );
  });

  test('an existing WAV wins and is never rewritten by the scan', () async {
    const fileId = 1783917062;
    final opusPath = p.join(_exports.path, '$fileId.opus');
    final wavPath = p.join(_exports.path, '$fileId.wav');
    final wavBytes = wavForOpus(2 * opusFrameBytes);
    File(opusPath).writeAsBytesSync(opusPayload(2));
    File(wavPath).writeAsBytesSync(wavBytes);
    final wavModified = File(wavPath).lastModifiedSync();
    final calls = <String>[];
    final c = _controller(wavConverter: _forbiddenConverter(calls));

    await c.refreshLocalFiles();
    await _settle();

    expect(calls, isEmpty);
    expect(c.exportedPaths, [wavPath]);
    expect(File(wavPath).readAsBytesSync(), wavBytes);
    expect(File(wavPath).lastModifiedSync(), wavModified);
    expect(File(p.join(_exports.path, '$fileId.ogg')).existsSync(), isFalse);
  });

  test('a `.opus.bin` row is listed without a WAV or a duration', () async {
    const fileId = 1783917063;
    final binPath = p.join(_exports.path, '$fileId.opus.bin');
    // Even WAV-shaped ciphertext must not be parsed for a duration.
    File(binPath).writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
    final calls = <String>[];
    final c = _controller(wavConverter: _forbiddenConverter(calls));

    await c.refreshLocalFiles();
    await _settle();

    expect(
      c.exportedPaths,
      [binPath],
      reason: 'the row must stay for delete/diagnosis',
    );
    expect(calls, isEmpty);
    expect(
      c.localDurationForPath(binPath),
      isNull,
      reason: 'ciphertext has no known duration',
    );
    await _settle();
    expect(
      c.localDurationForPath(binPath),
      isNull,
      reason: 'null is never cached, but no retry may create a fake duration',
    );
    expect(File(p.join(_exports.path, '$fileId.wav')).existsSync(), isFalse);
    expect(
      File(p.join(_exports.path, '$fileId.wav.part')).existsSync(),
      isFalse,
    );
    expect(File(p.join(_exports.path, '$fileId.ogg')).existsSync(), isFalse);
    expect(
      File(p.join(_exports.path, '$fileId.opus.bin.ogg')).existsSync(),
      isFalse,
    );

    await c.playExported(binPath);
    expect(c.errorMessage, '加密未解密，不可播放');
    expect(c.statusMessage, '无法播放');
    expect(c.playingPath, isNull);
  });

  test('a cleaned WAV marker restores its label without converting', () async {
    const fileId = 1783917064;
    final opusPath = p.join(_exports.path, '$fileId.opus');
    File(opusPath).writeAsBytesSync(opusPayload(2));
    final fingerprint = await WavCleanup.readOpusFingerprint(File(opusPath));
    expect(fingerprint, isNotNull);
    expect(
      await WavCleanupMarkerStore(_exports).write(
        WavCleanupMarker(
          fileId: fileId,
          fingerprint: fingerprint!,
          wavLabel: '会议',
        ),
      ),
      isTrue,
    );

    final calls = <String>[];
    final c = _controller(wavConverter: _forbiddenConverter(calls));
    await c.refreshLocalFiles();
    await _settle();

    expect(calls, isEmpty);
    expect(c.exportedPaths, [opusPath]);
    expect(File(p.join(_exports.path, '$fileId.wav')).existsSync(), isFalse);
    expect(
      c
          .recordingView(RecordingReference(fileId: fileId, path: opusPath))
          .title,
      '会议',
    );
  });
}

/// Minimal BLE stand-in: the catalogue pass never talks to the device.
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
