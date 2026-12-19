// Save/share name-conflict and rollback contract (the B/C fixes of this round).
//
// Saving to a user folder must never overwrite what is already there: the
// first free stem in `<stem>`, `<stem> (1)`, … is reserved for the audio and
// its transcript together, a reserved-but-abandoned placeholder is rolled
// back, and a failed item leaves no half-written file (no final name, no
// temp). Sharing is all-or-nothing: a batch that fails anywhere removes every
// `.ogg`, `.txt` and temp it created, and a take that is still active (paused
// or recording) is refused before anything is written.
//
// Failure injection is deterministic: an empty `.opus` source fails inside
// `OggOpus.writePlayableTo` after the target placeholder exists, an
// unreadable (chmod 000) source fails inside the copy after the temp exists,
// and a locked take is built through the controller's own realtime-state
// path. No test sleeps on wall-clock timing.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

/// Removes read permission (or restores it) so a copy/read fails at the
/// filesystem level at a chosen point. `dart:io` has no chmod, so this shells
/// out; octal 644 is decimal 420.
Future<void> _setReadable(File file, bool readable) async {
  final result = await Process.run('chmod', [
    readable ? '644' : '000',
    file.path,
  ]);
  expect(
    result.exitCode,
    0,
    reason: 'chmod injection must succeed for the test to be meaningful',
  );
}

late AppTestRoot _root;
late Directory _exports;

RecorderController _controller({BleService? ble, bool readyLink = false}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble ?? _SilentBle(),
  );
  if (readyLink) {
    controller
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
  }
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
  // Created eagerly: the sentinel files need the directory before the first
  // save call, and a non-existent destination would mask the contract.
  dir.createSync(recursive: true);
  return dir;
}

/// Empties (removes) the share directory so a test can assert exactly what a
/// prepare call leaves behind.
Future<Directory> _freshShareDir() async {
  final dir = await appTestShareDir();
  if (await dir.exists()) await dir.delete(recursive: true);
  return dir;
}

File _sentinel(File file, String marker) {
  file.writeAsStringSync(marker, flush: true);
  return file;
}

void _expectUnchanged(File file, String marker) {
  expect(
    file.existsSync(),
    isTrue,
    reason: '${p.basename(file.path)} must survive untouched',
  );
  expect(
    file.readAsStringSync(),
    marker,
    reason: '${p.basename(file.path)} must not be overwritten',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('local_save_conflict_');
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

  // ── saveLocalCopies: existing names are never overwritten ──────────
  group('saveLocalCopies conflict stems', () {
    test('an existing .ogg sentinel forces "stem (1)" for audio and .txt',
        () async {
      const stem = '2001_会议';
      final source = File(p.join(_exports.path, '$stem.opus'))
        ..writeAsBytesSync(opusPayload(3));
      final destination = _freshDestination('save_ogg_sentinel');
      final sentinelOgg = _sentinel(
        File(p.join(destination.path, '$stem.ogg')),
        'OGG-SENTINEL',
      );

      final c = _controller();
      c.transcriptsByPath[source.path] = '转写内容';
      final result = await c.saveLocalCopies([source.path], destination.path);

      expect(result.audios, 1);
      expect(result.transcripts, 1);
      expect(result.failed, isEmpty);
      _expectUnchanged(sentinelOgg, 'OGG-SENTINEL');
      final ogg = File(p.join(destination.path, '$stem (1).ogg'));
      final text = File(p.join(destination.path, '$stem (1).txt'));
      expect(
        ogg.existsSync(),
        isTrue,
        reason: 'the audio takes the first free stem',
      );
      expect(
        text.existsSync(),
        isTrue,
        reason: 'the transcript shares the chosen stem',
      );
      expect(OggOpus.isOgg(ogg.readAsBytesSync()), isTrue);
      expect(text.readAsStringSync(), '转写内容');
      expect(
        _fileNames(destination),
        unorderedEquals(['$stem.ogg', '$stem (1).ogg', '$stem (1).txt']),
        reason: 'no temp or stray placeholder may remain',
      );
    });

    test('an existing .txt sentinel rolls back its audio placeholder first',
        () async {
      const stem = '2002_纪要';
      final source = File(p.join(_exports.path, '$stem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final destination = _freshDestination('save_txt_sentinel');
      final sentinelTxt = _sentinel(
        File(p.join(destination.path, '$stem.txt')),
        'TXT-SENTINEL',
      );

      final c = _controller();
      c.transcriptsByPath[source.path] = '纪要内容';
      final result = await c.saveLocalCopies([source.path], destination.path);

      expect(result.audios, 1);
      expect(result.transcripts, 1);
      expect(result.failed, isEmpty);
      _expectUnchanged(sentinelTxt, 'TXT-SENTINEL');
      expect(
        File(p.join(destination.path, '$stem.ogg')).existsSync(),
        isFalse,
        reason: 'the abandoned audio placeholder at <stem>.ogg must be '
            'removed when the paired .txt name is taken',
      );
      expect(
        File(p.join(destination.path, '$stem (1).ogg')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(destination.path, '$stem (1).txt')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(destination.path, '$stem (1).txt')).readAsStringSync(),
        '纪要内容',
        reason: 'audio and transcript must share the conflict-free stem',
      );
      expect(
        _fileNames(destination),
        unorderedEquals(['$stem.txt', '$stem (1).ogg', '$stem (1).txt']),
      );
    });

    test('an existing .wav sentinel forces "stem (1).wav" for the copy',
        () async {
      const stem = '2003_备忘';
      final source = File(p.join(_exports.path, '$stem.wav'))
        ..writeAsBytesSync(wavForOpus(opusPayload(2).length));
      final destination = _freshDestination('save_wav_sentinel');
      final sentinelWav = _sentinel(
        File(p.join(destination.path, '$stem.wav')),
        'WAV-SENTINEL',
      );

      final c = _controller();
      c.transcriptsByPath[source.path] = '一行转写';
      final result = await c.saveLocalCopies([source.path], destination.path);

      expect(result.audios, 1);
      expect(result.transcripts, 1);
      expect(result.failed, isEmpty);
      _expectUnchanged(sentinelWav, 'WAV-SENTINEL');
      final copy = File(p.join(destination.path, '$stem (1).wav'));
      final text = File(p.join(destination.path, '$stem (1).txt'));
      expect(copy.existsSync(), isTrue);
      expect(text.existsSync(), isTrue, reason: 'same stem as the audio');
      expect(copy.readAsBytesSync(), equals(source.readAsBytesSync()));
      expect(text.readAsStringSync(), '一行转写');
      expect(
        _fileNames(destination),
        unorderedEquals(['$stem.wav', '$stem (1).wav', '$stem (1).txt']),
      );
    });

    test('saving again produces a second, then a third disjoint group',
        () async {
      const stem = '2004_重复';
      final source = File(p.join(_exports.path, '$stem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final raw = source.readAsBytesSync();
      final destination = _freshDestination('save_repeat');

      final c = _controller();
      c.transcriptsByPath[source.path] = '重复转写';
      for (var round = 0; round < 3; round++) {
        final result = await c.saveLocalCopies([source.path], destination.path);
        expect(result.audios, 1, reason: 'round $round');
        expect(result.transcripts, 1, reason: 'round $round');
        expect(result.failed, isEmpty, reason: 'round $round');
      }

      final expected = <String>[
        for (var i = 0; i < 3; i++)
          ...[i == 0 ? '$stem.ogg' : '$stem ($i).ogg',
              i == 0 ? '$stem.txt' : '$stem ($i).txt'],
      ];
      expect(_fileNames(destination), unorderedEquals(expected));
      // Group 0 must survive the later saves byte-for-byte.
      expect(
        File(p.join(destination.path, '$stem.ogg')).readAsBytesSync(),
        equals(OggOpus.muxRawFrames(raw)),
      );
      for (var i = 0; i < 3; i++) {
        final audio = i == 0 ? '$stem.ogg' : '$stem ($i).ogg';
        expect(
          File(p.join(destination.path, audio)).readAsBytesSync(),
          equals(OggOpus.muxRawFrames(raw)),
          reason: '$audio is a faithful playable copy',
        );
        final text = i == 0 ? '$stem.txt' : '$stem ($i).txt';
        expect(
          File(p.join(destination.path, text)).readAsStringSync(),
          '重复转写',
        );
      }
    });

    test('two batch items with the same stem never share a candidate',
        () async {
      const stem = '2005_同名';
      final opus = File(p.join(_exports.path, '$stem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final wav = File(p.join(_exports.path, '$stem.wav'))
        ..writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
      final destination = _freshDestination('save_batch_stem');

      final c = _controller();
      final result = await c.saveLocalCopies(
        [opus.path, wav.path],
        destination.path,
      );

      expect(result.audios, 2);
      expect(result.failed, isEmpty);
      expect(
        _fileNames(destination),
        unorderedEquals(['$stem.ogg', '$stem (1).wav']),
        reason: 'claimedStems must keep the two items on different stems',
      );
    });
  });

  // ── saveLocalCopies: a failed item leaves no half-written file ─────
  group('saveLocalCopies failure rollback', () {
    test('an empty .opus fails after the placeholder exists and leaves nothing',
        () async {
      const stem = '2006_空文件';
      final source = File(p.join(_exports.path, '$stem.opus'))
        ..writeAsBytesSync(const <int>[]); // fails inside writePlayableTo
      final destination = _freshDestination('save_empty_opus');

      final c = _controller();
      c.transcriptsByPath[source.path] = '不应被写出';
      final result = await c.saveLocalCopies([source.path], destination.path);

      expect(result.audios, 0);
      expect(result.transcripts, 0);
      expect(result.failed.single, contains('$stem.opus'));
      expect(
        _fileNames(destination),
        isEmpty,
        reason: 'the reserved placeholder and any temp must be rolled back',
      );
      expect(
        File(p.join(destination.path, '$stem.txt')).existsSync(),
        isFalse,
        reason: 'the transcript is not written for a failed item',
      );
    });

    test('an unreadable WAV fails inside the copy and leaves no temp behind',
        () async {
      const stem = '2007_不可读';
      final source = File(p.join(_exports.path, '$stem.wav'))
        ..writeAsBytesSync(wavForOpus(2 * opusFrameBytes));
      // The exists() check passes, the target placeholder and the scratch
      // temp are created, and only then does reading the source fail.
      await _setReadable(source, false);
      final destination = _freshDestination('save_unreadable_wav');

      final c = _controller();
      c.transcriptsByPath[source.path] = '不应被写出';
      try {
        final result = await c.saveLocalCopies(
          [source.path],
          destination.path,
        );
        expect(result.audios, 0);
        expect(result.transcripts, 0);
        expect(result.failed.single, contains('$stem.wav'));
        expect(
          _fileNames(destination),
          isEmpty,
          reason: 'a failed copy must not leave the placeholder or a '
              'half-written temp under a user-visible name',
        );
        expect(
          destination
              .listSync(followLinks: false)
              .whereType<File>()
              .where((f) => p.basename(f.path).endsWith('.tmp')),
          isEmpty,
          reason: 'no scratch file may survive',
        );
      } finally {
        await _setReadable(source, true);
      }
    });

    test('a mixed batch keeps the good item and reports the bad ones',
        () async {
      const goodStem = '2008_完好';
      const emptyStem = '2009_空文件';
      const missingStem = '2010_不存在';
      final good = File(p.join(_exports.path, '$goodStem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final empty = File(p.join(_exports.path, '$emptyStem.opus'))
        ..writeAsBytesSync(const <int>[]);
      final missing = File(p.join(_exports.path, '$missingStem.opus'));
      final destination = _freshDestination('save_mixed_rollback');

      final c = _controller();
      c.transcriptsByPath[good.path] = '完好转写';
      final result = await c.saveLocalCopies(
        [good.path, empty.path, missing.path],
        destination.path,
      );

      expect(result.audios, 1);
      expect(result.transcripts, 1);
      expect(result.failed, hasLength(2));
      expect(result.failed[0], contains('$emptyStem.opus'));
      expect(result.failed[1], contains('$missingStem.opus'));
      expect(
        _fileNames(destination),
        unorderedEquals(['$goodStem.ogg', '$goodStem.txt']),
        reason: 'failed items leave nothing, good items survive',
      );
    });
  });

  // ── an active take is refused before anything is written ───────────
  group('active-take refusal', () {
    test('saveLocalCopies refuses a locked take without products', () async {
      final ble = _FakeBle();
      final c = _controller(ble: ble, readyLink: true);
      final lockedId = await _beginPausedTake(c, ble);
      final lockedPath = _root.exportPath(lockedId);
      File(lockedPath).writeAsBytesSync(opusPayload(2));
      final destination = _freshDestination('save_locked_take');

      final result = await c.saveLocalCopies([lockedPath], destination.path);

      expect(result.audios, 0);
      expect(result.transcripts, 0);
      expect(result.failed.single, contains(p.basename(lockedPath)));
      expect(
        _fileNames(destination),
        isEmpty,
        reason: 'a locked take must not be exported',
      );
      expect(
        File(lockedPath).existsSync(),
        isTrue,
        reason: 'the refusal never touches the source',
      );
    });

    test('prepareLocalSharePaths refuses before writing anything', () async {
      final ble = _FakeBle();
      final c = _controller(ble: ble, readyLink: true);
      final lockedId = await _beginPausedTake(c, ble);
      final lockedPath = _root.exportPath(lockedId);
      File(lockedPath).writeAsBytesSync(opusPayload(2));
      // A healthy second item: the pre-check must still refuse the whole
      // batch with zero products.
      const goodStem = '2012_完好';
      final good = File(p.join(_exports.path, '$goodStem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      c.transcriptsByPath[good.path] = '完好转写';
      final shareDir = await _freshShareDir();

      await expectLater(
        c.prepareLocalSharePaths([lockedPath, good.path]),
        throwsA(
          isA<StateError>().having(
            (e) => e.toString(),
            'message',
            contains('录音保存后再试'),
          ),
        ),
      );

      expect(
        shareDir.existsSync(),
        isFalse,
        reason: 'the batch is refused before the share directory is created',
      );
      expect(
        File(lockedPath).existsSync(),
        isTrue,
        reason: 'the refusal never touches the source',
      );
    });
  });

  // ── prepareLocalSharePaths: all-or-nothing cleanup ─────────────────
  group('prepareLocalSharePaths cleanup', () {
    test('a mid-batch failure removes the earlier .ogg and .txt', () async {
      const goodStem = '2013_会议';
      const badStem = '2014_空文件';
      final good = File(p.join(_exports.path, '$goodStem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final bad = File(p.join(_exports.path, '$badStem.opus'))
        ..writeAsBytesSync(const <int>[]);
      final c = _controller();
      c.transcriptsByPath[good.path] = '会议转写';
      final shareDir = await _freshShareDir();

      LocalSharePreparationException? error;
      try {
        await c.prepareLocalSharePaths([good.path, bad.path]);
      } on LocalSharePreparationException catch (e) {
        error = e;
      }

      expect(error, isNotNull, reason: 'a failed item aborts the share');
      expect(error!.failed.single, contains('$badStem.opus'));
      expect(error.failed.single, contains('无法生成可播放文件'));
      expect(
        _fileNames(shareDir),
        isEmpty,
        reason: 'the prepared .ogg and .txt of earlier items are cleaned up '
            'together with the failed one',
      );
    });

    test('a failed .txt rename cleans the whole batch', () async {
      const goodStem = '2015_会议';
      const badStem = '2016_卡壳';
      final good = File(p.join(_exports.path, '$goodStem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final bad = File(p.join(_exports.path, '$badStem.opus'))
        ..writeAsBytesSync(opusPayload(2));
      final c = _controller();
      c.transcriptsByPath[good.path] = '会议转写';
      c.transcriptsByPath[bad.path] = '卡壳转写';
      final shareDir = await _freshShareDir();
      // A directory occupies <badStem>.txt: the sidecar rename deterministically
      // fails (EISDIR), so the item fails after its .ogg has been prepared.
      Directory(p.join(shareDir.path, '$badStem.txt')).createSync(
        recursive: true,
      );

      LocalSharePreparationException? error;
      try {
        await c.prepareLocalSharePaths([good.path, bad.path]);
      } on LocalSharePreparationException catch (e) {
        error = e;
      }

      expect(error, isNotNull, reason: 'a failed sidecar aborts the share');
      expect(error!.failed.single, contains('$badStem.opus'));
      expect(error.failed.single, contains('无法写入转写'));
      expect(
        _fileNames(shareDir),
        isEmpty,
        reason: 'the prepared .ogg and .txt of earlier items are cleaned up '
            'together with the failed one',
      );
      expect(
        Directory(p.join(shareDir.path, '$badStem.txt')).existsSync(),
        isTrue,
        reason: 'the pre-existing directory is not this call\'s product',
      );
      expect(
        shareDir
            .listSync(followLinks: false)
            .whereType<File>()
            .where((f) => p.basename(f.path).endsWith('.tmp')),
        isEmpty,
      );
    });
});
}

// ── harness ──────────────────────────────────────────────────────────────

int _idCounter = 0;

/// A fileId well after "now" so the §2.3 timestamp gate can pass.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _idCounter++;
}

/// Starts an App take and pauses it, leaving the take open on the device
/// (the same construction `paused_take_lock_test.dart` uses). The local
/// mirror of [returned id] stays audio-locked: save/share must refuse it.
Future<int> _beginPausedTake(RecorderController c, _FakeBle ble) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  final fileId = _newFileId();
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(active: false, fileId: fileId),
  );
  await c.pauseRecord();
  ble.emitStatus(2);
  await _until(() => c.recordingPaused, reason: 'paused take');
  return fileId;
}

Future<void> _until(
  bool Function() ready, {
  String? reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(ready(), isTrue, reason: reason ?? 'condition was not reached');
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

/// Minimal BLE stand-in: answers the start probe as "device idle" and
/// forwards the pause status so the take becomes a paused (locked) take.
class _FakeBle extends FakeBleServiceBase {
  bool? deviceInfoRecording = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() => emitDeviceInfo(recording));
      }
      return;
    }
    // Start/pause/list writes are ignored; the test drives the state
    // transitions explicitly.
  }

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  void emitStatus(int status) {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList([status]),
      ),
    );
  }
}

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
