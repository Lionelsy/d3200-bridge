// Bounded Opus integrity gate before destructive local/device actions.
//
// The gate is an *extra* proof on top of the byte/duration completeness rule:
//
//   * a finalize-tail claim may only become a device-delete candidate when the
//     exact local `.opus` passes a bounded first/middle/last frame probe;
//   * a derived WAV may only be unlinked when its source `.opus` passes the
//     same probe (the WAV may be the only locally readable copy).
//
// Covered here:
//   ① exact-length but undecodable `.opus` never completes a claim and never
//     queues a device delete;
//   ② first/middle/last samples passing lets the claim complete and the
//     `1A/10` delete intent reach the wire;
//   ③ the probe is bounded: at most three frames are decoded, never the whole
//     file (counting decoder seam);
//   ④ a failure keeps the claim and the device file, and the short-lived
//     failure memory expires / is invalidated by rewritten bytes instead of
//     blocking a repaired file forever;
//   ⑤ WAV cleanup keeps the WAV when the source `.opus` fails the probe.
//
// The host test runner has no libopus (the flutter_opus plugin resolves
// `opus_decoder_create` from the process, which is not linked here), so every
// probe uses the production `decoderFactory` seam with a counting fake. The
// controller seam wraps the real `OpusSampleProbe.check`, so offsets, file
// reads, per-frame reset and disposal are the production code paths.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/audio/opus_pcm_decoder.dart';
import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/opus_sample_memory.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _settingsDir;

/// Synthetic file ids are intentionally far in the future: the controller's
/// timestamp gates reject files “recorded” before the process started.
int _fileIdCounter = 0;
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 5000 + _fileIdCounter++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_opus_integrity_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_opus_integrity_settings_',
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
    final exports = _root.exportsDir;
    if (await exports.exists()) {
      await exports.delete(recursive: true);
    }
    await exports.create(recursive: true);
    for (final path in [
      _root.transcriptsFile.path,
      '${_root.transcriptsFile.path}.tmp',
    ]) {
      try {
        if (await File(path).exists()) await File(path).delete();
      } catch (_) {}
    }
    try {
      if (await AppSettingsStore.debugFileOverride!.exists()) {
        await AppSettingsStore.debugFileOverride!.delete();
      }
    } catch (_) {}
  });

  // ── ②/③ bounded sampling contract ────────────────────────────────────
  group('OpusSampleProbe bounded sampling', () {
    test('sampleOffsets dedupes to first/middle/last and rejects unaligned '
        'lengths', () {
      expect(OpusSampleProbe.sampleOffsets(0), isEmpty);
      expect(OpusSampleProbe.sampleOffsets(-160), isEmpty);
      expect(
        OpusSampleProbe.sampleOffsets(OggOpus.frameSize - 1),
        isEmpty,
        reason: 'a partial final frame is not an exact export',
      );
      expect(OpusSampleProbe.sampleOffsets(OggOpus.frameSize + 1), isEmpty);

      // Fewer than three whole frames collapse to the deduped set.
      expect(OpusSampleProbe.sampleOffsets(160), [0]);
      expect(OpusSampleProbe.sampleOffsets(320), [0, 160]);
      expect(OpusSampleProbe.sampleOffsets(480), [0, 160, 320]);

      // 1000 frames: first, middle ((999) ~/ 2 = 499) and last.
      expect(OpusSampleProbe.sampleOffsets(1000 * 160), [
        0,
        499 * 160,
        999 * 160,
      ]);
      for (final length in [160, 320, 480, 1000 * 160]) {
        expect(
          OpusSampleProbe.sampleOffsets(length).length,
          lessThanOrEqualTo(OpusSampleProbe.maxSamples),
        );
      }
    });

    test('check decodes only the first, middle and last frame of a large '
        'file', () async {
      final path = await _writeTaggedOpusFrames(9001, 1000);
      final log = _DecodeLog();
      final verdict = await OpusSampleProbe.check(
        path,
        decoderFactory: () => _ScriptedDecoder(log, _DecodeResult.ok),
      );

      expect(verdict, OpusSampleVerdict.ok);
      expect(log.decodedFrameTags, [
        0,
        499 & 0xFF,
        999 & 0xFF,
      ], reason: 'the decoder saw exactly the head, middle and tail frames');
      expect(log.decodeCalls, 3);
      expect(
        log.decodeCalls,
        lessThanOrEqualTo(OpusSampleProbe.maxSamples),
        reason: 'never a whole-file decode (1000 frames exist)',
      );
      expect(log.resetCalls, 3, reason: 'every sample resets PLC state');
      expect(log.disposeCalls, 1);
    });

    test('check fails at the first undecodable sample without touching the '
        'rest of the file', () async {
      final path = await _writeTaggedOpusFrames(9002, 1000);
      final log = _DecodeLog();
      final verdict = await OpusSampleProbe.check(
        path,
        decoderFactory: () => _ScriptedDecoder(log, _DecodeResult.nullPacket),
      );

      expect(verdict, OpusSampleVerdict.undecodable);
      expect(log.decodeCalls, 1, reason: 'fail closed on the first sample');
      expect(log.decodedFrameTags, [0]);
      expect(log.disposeCalls, 1);
    });

    test('check maps unaligned, wrong-size and unavailable results to '
        'fail-closed verdicts', () async {
      final unaligned = File(p.join(_root.exportsDir.path, '9003.opus'))
        ..writeAsBytesSync(List<int>.filled(161, 0x11));
      final oddLog = _DecodeLog();
      expect(
        await OpusSampleProbe.check(
          unaligned.path,
          decoderFactory: () => _ScriptedDecoder(oddLog, _DecodeResult.ok),
        ),
        OpusSampleVerdict.oddLength,
      );
      expect(
        oddLog.decodeCalls,
        0,
        reason: 'length is checked before decoding',
      );

      final aligned = await _writeTaggedOpusFrames(9004, 3);
      final shortPcmLog = _DecodeLog();
      expect(
        await OpusSampleProbe.check(
          aligned,
          decoderFactory: () => _ScriptedDecoder(
            shortPcmLog,
            _DecodeResult.ok,
            pcmBytes: OpusSampleProbe.pcmBytesPerFrame ~/ 2,
          ),
        ),
        OpusSampleVerdict.oddLength,
        reason: 'a 10 ms PCM block is not one 20 ms device frame',
      );
      expect(shortPcmLog.decodeCalls, 1);

      final unavailableLog = _DecodeLog();
      expect(
        await OpusSampleProbe.check(
          aligned,
          decoderFactory: () =>
              _ScriptedDecoder(unavailableLog, _DecodeResult.unavailable),
        ),
        OpusSampleVerdict.unavailable,
      );
      expect(unavailableLog.decodeCalls, 0);

      final fullScaleLog = _DecodeLog();
      expect(
        await OpusSampleProbe.check(
          aligned,
          decoderFactory: () =>
              _ScriptedDecoder(fullScaleLog, _DecodeResult.fullScale),
        ),
        OpusSampleVerdict.fullScaleNoise,
      );
      expect(fullScaleLog.decodeCalls, 3);

      expect(
        await OpusSampleProbe.check(
          p.join(_root.exportsDir.path, 'missing.opus'),
          decoderFactory: () =>
              _ScriptedDecoder(_DecodeLog(), _DecodeResult.ok),
        ),
        OpusSampleVerdict.ioError,
      );
    });
  });

  // ── ①/②/④ finalize-tail claim → device delete ─────────────────────────
  group('finalize-tail claim completion', () {
    test(
      'exact-length but undecodable .opus keeps the claim and never queues a '
      'device delete',
      () async {
        final fileId = _newFileId();
        final entry = _entry(fileId, frames: 1000);
        final path = await _writeTaggedOpusFrames(fileId, 1000);
        final log = _DecodeLog();
        final ble = _TestBle();
        final c = _controller(
          ble: ble,
          // Hold the flush so “no delete intent” is asserted deterministically.
          deleteFlushDelay: const Duration(seconds: 5),
          probe: (path) => OpusSampleProbe.check(
            path,
            decoderFactory: () =>
                _ScriptedDecoder(log, _DecodeResult.nullPacket),
          ),
        );
        c.files = [entry];
        c.localPathsByFileId[fileId] = path;
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: path,
          manifestBytes: entry.payloadBytes,
        );

        await c.completeOfflineDeleteClaimsForTesting({fileId});

        expect(
          File(path).lengthSync(),
          entry.payloadBytes,
          reason: 'the byte rule alone would accept this file',
        );
        expect(c.offlineDeleteClaimCount, 1);
        expect(c.pendingDeviceDeleteCount, 0);
        expect(ble.deleteFrames, isEmpty);
        expect(log.decodeCalls, 1);
        final status = c.deviceDeleteStatusForFileId(fileId);
        expect(status, isNotNull);
        expect(status!.stage, DeviceDeleteStage.kept);
        expect(status.reason, DeviceDeleteReason.localIncomplete);
        expect(status.localCopyConfirmed, isFalse);
      },
    );

    test(
      'passing head/middle/tail samples completes the claim and triggers the '
      'device delete',
      () async {
        final fileId = _newFileId();
        final entry = _entry(fileId, frames: 1000);
        final path = await _writeTaggedOpusFrames(fileId, 1000);
        final log = _DecodeLog();
        final ble = _TestBle();
        final c = _controller(
          ble: ble,
          probe: (path) => OpusSampleProbe.check(
            path,
            decoderFactory: () => _ScriptedDecoder(log, _DecodeResult.ok),
          ),
        );
        c.files = [entry];
        // The device lists the file exactly as the row claims. The row is
        // display state: the delete is only authorised by the inventory
        // generation the queued candidate asks the device for.
        ble.deviceFiles[fileId] = entry.sizeBytes;
        c.localPathsByFileId[fileId] = path;
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: path,
          manifestBytes: entry.payloadBytes,
        );

        await c.completeOfflineDeleteClaimsForTesting({fileId});

        expect(c.offlineDeleteClaimCount, 0);
        expect(c.pendingDeviceDeleteIds, [fileId]);
        expect(log.decodedFrameTags, [0, 499 & 0xFF, 999 & 0xFF]);
        expect(log.decodeCalls, 3);

        await _until(
          () => ble.deleteFrames.isNotEmpty,
          reason: 'the 1A/10 delete write reached the fake wire',
        );
        expect(ble.deleteFrames, hasLength(1));
      },
    );

    test('a remembered failure skips the same bytes but a rewritten file is '
        'probed again and can complete', () async {
      final fileId = _newFileId();
      final entry = _entry(fileId, frames: 1000);
      final path = await _writeTaggedOpusFrames(fileId, 1000);
      final log = _DecodeLog();
      final ble = _TestBle();
      var result = _DecodeResult.nullPacket;
      final c = _controller(
        ble: ble,
        deleteFlushDelay: const Duration(seconds: 5),
        probe: (path) => OpusSampleProbe.check(
          path,
          decoderFactory: () => _ScriptedDecoder(log, result),
        ),
      );
      c.files = [entry];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      // First pass: the probe fails; the claim and device file stay.
      await c.completeOfflineDeleteClaimsForTesting({fileId});
      expect(c.offlineDeleteClaimCount, 1);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
      expect(c.opusSampleProbeCountForTesting, 1);
      expect(log.decodeCalls, 1);

      // Same path + same length + same mtime: the memory answers, so the
      // file is not decoded again — but the claim is still kept.
      await c.completeOfflineDeleteClaimsForTesting({fileId});
      expect(c.offlineDeleteClaimCount, 1);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(c.opusSampleProbeCountForTesting, 1);
      expect(log.decodeCalls, 1);
      expect(ble.deleteFrames, isEmpty);

      // Repair/re-download changes the bytes identity (length stays exact,
      // mtime changes). The memory must not block the retry.
      result = _DecodeResult.ok;
      final repaired = await _writeTaggedOpusFrames(fileId, 1000, tagBase: 1);
      File(repaired)
          .setLastModifiedSync(DateTime.now().add(const Duration(days: 1)));

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      expect(c.opusSampleProbeCountForTesting, 2);
      expect(log.decodeCalls, 4, reason: '1 failed sample + 3 good samples');
      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteIds, [fileId]);
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'the 5 s flush delay has not elapsed yet',
      );
    });

    test('a claim replaced while its probe is pending does not abandon the '
        'remaining claims', () async {
      final doneId = _newFileId();
      final replacedId = _newFileId();
      final doneEntry = _entry(doneId, frames: 100);
      final replacedEntry = _entry(replacedId, frames: 100);
      final donePath = await _writeTaggedOpusFrames(doneId, 100);
      final replacedPath = await _writeTaggedOpusFrames(replacedId, 100);
      final ble = _TestBle();
      final gate = Completer<OpusSampleVerdict>();
      final probed = <String>[];
      final c = _controller(
        ble: ble,
        deleteFlushDelay: const Duration(seconds: 5),
        probe: (path) {
          probed.add(path);
          if (probed.length == 1) return gate.future;
          return Future.value(OpusSampleVerdict.ok);
        },
      );
      c.files = [doneEntry, replacedEntry];
      c.localPathsByFileId[doneId] = donePath;
      c.localPathsByFileId[replacedId] = replacedPath;
      c.seedOfflineDeleteClaimForTesting(
        fileId: doneId,
        opusPath: donePath,
        manifestBytes: doneEntry.payloadBytes,
      );
      c.seedOfflineDeleteClaimForTesting(
        fileId: replacedId,
        opusPath: replacedPath,
        manifestBytes: replacedEntry.payloadBytes,
      );

      final pending = c.completeOfflineDeleteClaimsForTesting({
        doneId,
        replacedId,
      });
      await _until(() => probed.isNotEmpty, reason: 'first claim probe');
      // Replace the first claim while its probe is awaiting.
      c.seedOfflineDeleteClaimForTesting(
        fileId: doneId,
        opusPath: donePath,
        manifestBytes: doneEntry.payloadBytes,
      );
      gate.complete(OpusSampleVerdict.ok);
      await pending;

      expect(probed, [donePath, replacedPath]);
      expect(c.offlineDeleteClaimCount, 1,
          reason: 'the replaced claim remains; the other claim completes');
      expect(c.pendingDeviceDeleteIds, [replacedId]);
      expect(ble.deleteFrames, isEmpty,
          reason: 'the queue flush delay has not elapsed');
    });

    test('disabling auto-delete mid-pass clears every claim without deleting',
        () async {
      final firstId = _newFileId();
      final secondId = _newFileId();
      final firstEntry = _entry(firstId, frames: 100);
      final secondEntry = _entry(secondId, frames: 100);
      final firstPath = await _writeTaggedOpusFrames(firstId, 100);
      final secondPath = await _writeTaggedOpusFrames(secondId, 100);
      final ble = _TestBle();
      final gate = Completer<OpusSampleVerdict>();
      final probed = <String>[];
      final c = _controller(
        ble: ble,
        deleteFlushDelay: const Duration(milliseconds: 20),
        probe: (path) {
          probed.add(path);
          if (probed.length == 1) return gate.future;
          return Future.value(OpusSampleVerdict.ok);
        },
      );
      c.files = [firstEntry, secondEntry];
      c.localPathsByFileId[firstId] = firstPath;
      c.localPathsByFileId[secondId] = secondPath;
      c.seedOfflineDeleteClaimForTesting(
        fileId: firstId,
        opusPath: firstPath,
        manifestBytes: firstEntry.payloadBytes,
      );
      c.seedOfflineDeleteClaimForTesting(
        fileId: secondId,
        opusPath: secondPath,
        manifestBytes: secondEntry.payloadBytes,
      );

      final pending = c.completeOfflineDeleteClaimsForTesting({
        firstId,
        secondId,
      });
      await _until(() => probed.isNotEmpty, reason: 'first claim probe');
      c.autoDeleteDeviceRecordings = false;
      gate.complete(OpusSampleVerdict.ok);
      await pending;
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(probed, hasLength(1),
          reason: 'the disabled pass stops at the current claim');
      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteIds, isEmpty);
      expect(ble.deleteFrames, isEmpty);
    });
  });

  // ── ④ the memory itself expires / is keyed by disk identity ────────────
  group('OpusSampleMemory', () {
    test('an entry expires after its TTL and a different byte identity is a '
        'different key', () {
      var now = DateTime(2026, 1, 1, 12);
      final memory = OpusSampleMemory(
        now: () => now,
        ttl: const Duration(minutes: 5),
      );
      const fileId = 42;
      const path = '/tmp/42.opus';
      memory.rememberFailure(
        fileId: fileId,
        path: path,
        length: 320,
        mtimeMs: 1000,
        verdict: OpusSampleVerdict.undecodable,
      );

      expect(
        memory.failureFor(
          fileId: fileId,
          path: path,
          length: 320,
          mtimeMs: 1000,
        ),
        OpusSampleVerdict.undecodable,
      );
      expect(
        memory.failureFor(
          fileId: fileId,
          path: path,
          length: 480,
          mtimeMs: 1000,
        ),
        isNull,
        reason: 'rewritten bytes retry immediately',
      );
      expect(
        memory.failureFor(
          fileId: fileId,
          path: path,
          length: 320,
          mtimeMs: 2000,
        ),
        isNull,
        reason: 'a new mtime retries immediately',
      );

      now = now.add(const Duration(minutes: 4, seconds: 59));
      expect(
        memory.failureFor(
          fileId: fileId,
          path: path,
          length: 320,
          mtimeMs: 1000,
        ),
        OpusSampleVerdict.undecodable,
      );
      now = now.add(const Duration(seconds: 1));
      expect(
        memory.failureFor(
          fileId: fileId,
          path: path,
          length: 320,
          mtimeMs: 1000,
        ),
        isNull,
        reason: 'the TTL is a retry opportunity, not a permanent block',
      );
      expect(memory.length, 0);
    });

    test('the map is bounded and libopus-unavailable uses a short backoff '
        'instead of a per-file entry', () {
      var now = DateTime(2026, 1, 1, 12);
      final memory = OpusSampleMemory(
        now: () => now,
        maxEntries: 2,
        unavailableBackoff: const Duration(seconds: 30),
      );

      for (var i = 0; i < 3; i++) {
        memory.rememberFailure(
          fileId: i,
          path: '/tmp/$i.opus',
          length: 160,
          mtimeMs: 1,
          verdict: OpusSampleVerdict.undecodable,
        );
      }
      expect(memory.length, 2, reason: 'oldest entry evicted');

      memory.rememberFailure(
        fileId: 9,
        path: '/tmp/9.opus',
        length: 160,
        mtimeMs: 1,
        verdict: OpusSampleVerdict.unavailable,
      );
      expect(memory.length, 2, reason: 'unavailable is never a file entry');

      memory.rememberUnavailable();
      expect(memory.unavailableBackoffActive, isTrue);
      now = now.add(const Duration(seconds: 29));
      expect(memory.unavailableBackoffActive, isTrue);
      now = now.add(const Duration(seconds: 1));
      expect(memory.unavailableBackoffActive, isFalse);
    });
  });

  // ── ⑤ WAV cleanup is protected by the same probe ───────────────────────
  group('WAV cleanup gate', () {
    test(
      'a WAV whose source .opus fails the probe is kept while a passing pair '
      'is still cleaned',
      () async {
        const badId = 4101;
        const goodId = 4102;
        final bad = writeWavPair(_root.exportsDir, badId, frames: 2);
        final good = writeWavPair(_root.exportsDir, goodId, frames: 3);
        final goodWavBytes = File(good.wavPath).lengthSync();
        final badOpusBytes = File(bad.opusPath).readAsBytesSync();
        final goodOpusBytes = File(good.opusPath).readAsBytesSync();
        final badLog = _DecodeLog();
        final goodLog = _DecodeLog();

        final c = _controller(
          ble: _TestBle(),
          probe: (path) => OpusSampleProbe.check(
            path,
            decoderFactory: () => _ScriptedDecoder(
              path == bad.opusPath ? badLog : goodLog,
              path == bad.opusPath
                  ? _DecodeResult.nullPacket
                  : _DecodeResult.ok,
            ),
          ),
        );

        await c.refreshLocalFiles();
        final plan = await c.prepareWavCleanup();
        expect(
          plan.candidates.map((candidate) => candidate.fileId),
          unorderedEquals([badId, goodId]),
        );

        final outcome = await c.executeWavCleanup(plan);

        // The failed pair stays completely intact.
        expect(File(bad.wavPath).existsSync(), isTrue);
        expect(File(bad.opusPath).readAsBytesSync(), badOpusBytes);
        expect(badLog.decodeCalls, 1, reason: 'failed closed on frame 1');

        // The proven pair still loses only its WAV.
        expect(File(good.wavPath).existsSync(), isFalse);
        expect(File(good.opusPath).readAsBytesSync(), goodOpusBytes);
        expect(
          goodLog.decodeCalls,
          greaterThan(0),
          reason: 'the gate ran for the pair that was allowed to proceed',
        );
        expect(outcome.deleted, 1);
        expect(outcome.freedBytes, goodWavBytes);
        expect(outcome.failed, hasLength(1));
        expect(
          outcome.failed.single,
          allOf(
            contains(p.basename(bad.wavPath)),
            contains('Opus 抽检失败，WAV 已保留'),
          ),
        );
        expect(c.errorMessage, contains('Opus 抽检失败，WAV 已保留'));
      },
    );
  });
}

// ── helpers ─────────────────────────────────────────────────────────────

OfflineFileEntry _entry(int fileId, {required int frames}) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: frames * 20);

RecorderController _controller({
  required _TestBle ble,
  required Future<OpusSampleVerdict> Function(String path) probe,
  Duration deleteFlushDelay = const Duration(milliseconds: 20),
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    opusSampleProbe: probe,
    deviceDeleteFlushDelay: deleteFlushDelay,
    deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListRunTimeout: const Duration(milliseconds: 100),
  );
  // No device answers in these tests; skip the ECDH handshake.
  controller.encryptReady = true;
  controller.connected = true;
  addTearDown(controller.dispose);
  return controller;
}

/// Writes `frames * 160` bytes; each frame's first byte is a tag derived from
/// its index so the fake decoder can prove which offsets were read.
Future<String> _writeTaggedOpusFrames(
  int fileId,
  int frames, {
  int tagBase = 0,
}) async {
  final path = p.join(_root.exportsDir.path, '$fileId.opus');
  final bytes = Uint8List(frames * OggOpus.frameSize);
  for (var index = 0; index < frames; index++) {
    bytes[index * OggOpus.frameSize] = (tagBase + index) & 0xFF;
  }
  await File(path).writeAsBytes(bytes, flush: true);
  return path;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Minimal recording BLE stand-in. The controller only needs `isConnected` and
/// `writeCommand` for the claim→delete handoff asserted here, plus an answer
/// to the inventory request a delete candidate is authorised by.
class _TestBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];

  /// Device-side inventory: fileId → list units, answered for each `1B/0E`
  /// request.
  final Map<int, int> deviceFiles = {};

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
    if (frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E) {
      final entries = Map<int, int>.of(deviceFiles);
      Timer.run(() => _emitListPage(entries));
    }
  }

  /// One complete `1B/0E` inventory page.
  void _emitListPage(Map<int, int> entries) {
    if (packetController.isClosed) return;
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.key + 1, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();
}

enum _DecodeResult { ok, nullPacket, unavailable, fullScale }

class _DecodeLog {
  final List<int> decodedFrameTags = [];
  int ensureStartedCalls = 0;
  int resetCalls = 0;
  int disposeCalls = 0;

  int get decodeCalls => decodedFrameTags.length;
}

/// Counting decoder seam. [OpusSampleProbe.check] owns the file reads and the
/// per-sample reset; this class only reports what it was asked to decode.
class _ScriptedDecoder extends OpusPcmDecoder {
  _ScriptedDecoder(
    this.log,
    this.result, {
    this.pcmBytes = OpusSampleProbe.pcmBytesPerFrame,
  });

  final _DecodeLog log;
  final _DecodeResult result;
  final int pcmBytes;

  @override
  bool ensureStarted() {
    log.ensureStartedCalls++;
    return result != _DecodeResult.unavailable;
  }

  @override
  void reset() {
    log.resetCalls++;
  }

  @override
  Uint8List? decodeFrame(Uint8List rawFrame) {
    log.decodedFrameTags.add(rawFrame[0]);
    switch (result) {
      case _DecodeResult.ok:
        return Uint8List(pcmBytes);
      case _DecodeResult.nullPacket:
        return null;
      case _DecodeResult.unavailable:
        return null;
      case _DecodeResult.fullScale:
        final pcm = Uint8List(pcmBytes);
        final data = ByteData.sublistView(pcm);
        for (var offset = 0; offset + 1 < pcm.length; offset += 2) {
          data.setInt16(offset, 30000, Endian.little);
        }
        return pcm;
    }
  }

  @override
  void dispose() {
    log.disposeCalls++;
  }
}
