// Realtime session correlation.
//
// These defects share one root cause: frames that carry no file id (1A/0A
// `done`, 1A/08 slices, 0x18/82 status, the device_info recording bit) are
// attributed to whatever session happens to be current, and starts that are
// still in flight are not tracked. The tests pin the ownership rules:
//
//  * realtime-start-inflight-drops-newer-file — a 1A/06 that arrives while
//    another `startForFile` is in flight must be merged, not dropped.
//  * realtime-pull-tail-done-hits-live-stream — an abandoned offline pull's
//    tail (1A/08 seq0, 1A/0A) must not reach the new live file.
//  * realtime-pause-timer-not-bound-to-file — the 2 s pause settle timer must
//    not end a take whose in-flight start later completes for the same file.
//  * realtime-stale-idle-deviceinfo-stops-new-take — a device_info received
//    before the take began must not stop it.
//  * realtime-status2-stale-pauses-new-take — a late 0x18/82 pause that
//    belongs to the previous take must not pause the new one.
//  * realtime-stop-fallback-stops-next-device-take — the 2 s stop fallback
//    must not stop a newer take.
//  * realtime-start-before-ecdh-session — no realtime start before the ECDH
//    session exists (and a failed handshake must not open one).
//  * realtime-live-take-then-pull-tail — once a live take attached the
//    realtime subscription, an offline pull's no-file-id tail must not be
//    buffered/replayed into the next take announced by 1A/06.
//  * realtime-pending-slice-after-stop — slices arriving after stop while an
//    aborted start still announces a target must not be replayed by a later
//    start for the same file.
//  * realtime-start-failure-pending — a failed start with a newer pending file
//    hands off to it; a stop during an in-flight start clears the queue and
//    never goes live.
//  * realtime-fileSize-zero-head — a real 97-byte 1A07 head with fileSize=0
//    still unwraps the file key and accepts growing encrypted slices.
//  * realtime-pause-finalize-resume-key — after the 2 s pause finalize, a
//    resume for the same file decrypts keyed slices without a new head.
//  * realtime-pre-live-pause — a device take paused before its first
//    live edge (held 1A/07) must never append a same-id export; a long-pause
//    continue opens fresh + quarantine and keeps `identityUnproven` sticky.
//  * realtime-device-proven-long-pause — a device take that reached live and
//    is still the device's current file appends across a long pause;
//    `liveObserved` is the journal proof, never App ownership.
//  * realtime-app-short-pause — an App take continued before the 2 s
//    device-key pause settle stays in the same live sink and appends.
//
// Everything is offline: a fake BleService or a direct packet controller plus
// synthetic frames. No device,
// no socket, no bridge, no real port. The 2 s pauses are real waits (the
// settle timer under test is a real Timer) with tight 4–8 s `_until` bounds.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

late Directory _root;

/// `DeviceCommands.stopBtTransport()` — 1A/11 has no `RxCmd` alias.
const int _stopBtTransportId = 0x11;

/// The export the realtime stream opens for [fileId] under the mocked
/// documents directory.
File _export(int fileId) =>
    File(p.join(_root.path, 'AnkerRecorder', 'exports', '$fileId.opus'));

/// Files the stream moved for [fileId] into `exports/.quarantine` (the key
/// sidecar is not counted).
List<File> _quarantined(int fileId) {
  final dir = Directory(
    p.join(_root.path, 'AnkerRecorder', 'exports', '.quarantine'),
  );
  if (!dir.existsSync()) return const [];
  return dir
      .listSync()
      .whereType<File>()
      .where((file) {
        final name = p.basename(file.path);
        return name.startsWith('$fileId.quarantined-') &&
            !name.endsWith('.key.json');
      })
      .toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp('r9_rt_settings_');
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    _root = await Directory.systemTemp.createTemp('r9_rt_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => _root.path,
        );
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await _root.delete(recursive: true);
    } catch (_) {}
  });

  // ── 1. pending start ─────────────────────────────────────────────────
  test(
    'a file requested while another start is in flight is not dropped',
    () async {
      final packets = StreamController<DecodedPacket>.broadcast();
      final writes = <List<int>>[];
      final releaseA = Completer<void>();
      final a = _newFileId();
      final b = _newFileId();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (frame) async {
          writes.add(List<int>.from(frame));
          if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId) &&
              _frameFileId(frame) == a) {
            await releaseA.future;
          }
        },
        crypto: DeviceCrypto(),
      );
      final states = <RealtimeStreamState>[];
      final statesSub = stream.stateStream.listen(states.add);
      addTearDown(() async {
        if (!releaseA.isCompleted) releaseA.complete();
        await statesSub.cancel();
        await stream.dispose();
        await packets.close();
      });

      final startA = stream.startForFile(a);
      await _until(
        () => writes.any(
          (f) =>
              _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
              _frameFileId(f) == a,
        ),
        reason: "A's 1A/07 start frame is on the wire",
      );
      // `_openSession` already opened A.opus, but the start command is still
      // blocked, so the session is not active yet.
      expect(stream.state.active, isFalse, reason: 'A is still starting');

      packets.add(_slice(0, 0x11));
      await _pump();
      expect(stream.state.bytesReceived, 160, reason: 'A received its slice');

      // The device reports a newer file while A's start is still in flight.
      // `1A/06` only announces it; the controller (here: the test) owns the
      // start request, so queue B explicitly.
      packets.add(_transportStatus(b));
      unawaited(stream.startForFile(b));
      await _pump();

      releaseA.complete();
      await startA;

      await _until(
        () => stream.state.active && stream.state.fileId == b,
        reason: 'the pending file $b must start after A finishes starting',
      );

      final startIds = writes
          .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId))
          .map(_frameFileId)
          .toList();
      expect(startIds, contains(a));
      expect(startIds, contains(b), reason: 'B must not be dropped');
      expect(
        startIds.indexOf(b),
        greaterThan(startIds.indexOf(a)),
        reason: 'B starts after A',
      );

      final switched = states
          .where(
            (s) => !s.active && s.fileId == a && s.finalizeReason == 'switch',
          )
          .toList();
      expect(
        switched,
        isNotEmpty,
        reason: "A must be finalized with 'switch', not overwritten by B",
      );
      expect(
        switched.last.bytesReceived,
        160,
        reason: 'a switch keeps the bytes A already received',
      );

      packets.add(_slice(0, 0x33));
      await _pump();
      expect(stream.state.fileId, b);
      expect(stream.state.bytesReceived, 160, reason: 'B counts only its own');

      await stream.stop();
      final aFile = _export(a);
      expect(
        await aFile.exists(),
        isTrue,
        reason: 'A.opus must survive the switch',
      );
      expect(
        (await aFile.readAsBytes()).length,
        160,
        reason: "A's export must not receive any of B's audio",
      );
      final bFile = _export(b);
      expect(await bFile.exists(), isTrue, reason: 'B.opus must exist');
      final bBytes = await bFile.readAsBytes();
      expect(bBytes.length, 160);
      expect(bBytes.first, 0xbc);
      expect(
        bBytes.skip(1).every((v) => v == 0x33),
        isTrue,
        reason: "only B's frames may land in B.opus",
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 2. abandoned pull tail ───────────────────────────────────────────
  test(
    'a cancelled offline pull tail cannot finalize or pollute the new live file',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      addTearDown(c.dispose);
      final x = _newFileId();
      final y = _newFileId();

      unawaited(
        c.downloadFileOverBle(
          OfflineFileEntry(
            fileId: x,
            sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
          ),
        ),
      );
      await _until(
        () => ble.startFramesFor(x).isNotEmpty,
        reason: 'the offline pull sent 1A/07 for $x',
      );

      ble.emitRecordStatus(y);
      await _until(
        () => ble.writes.any(
          (f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId),
        ),
        timeout: const Duration(seconds: 6),
        reason: '1A/11 stopBtTransport before the live start',
      );

      // The device can still be draining the abandoned transport. These frames
      // carry no file id and arrive before the live sink exists.
      ble.emitSlice(0, 0x22);
      ble.emitFileDone();
      await _pump();

      await _until(
        () => ble.startFramesFor(y).isNotEmpty,
        timeout: const Duration(seconds: 6),
        reason: 'the live 1A/07 for $y',
      );
      final stopIndex = ble.writes.indexWhere(
        (f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId),
      );
      final startIndex = ble.writes.indexWhere(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == y,
      );
      expect(
        stopIndex,
        lessThan(startIndex),
        reason: 'the old transport must be stopped before the new start',
      );

      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == y,
        reason: 'the live session for $y',
      );
      expect(
        c.realtimeState.finalizeReason,
        isNull,
        reason: "the pull's 1A/0A must not finalize the live file",
      );

      // A takeover-started session is deliberately suspect: the stop/drain
      // removed the old transport, but only its own 1A/07 head proves the
      // device is now streaming Y. Slice 0x22 arrived before that boundary
      // and must have been dropped.
      ble.emitShortHead(y);
      await _pump();
      expect(
        c.realtimeState.integritySuspect,
        isTrue,
        reason: 'a takeover-started session is never published as complete',
      );
      expect(
        c.realtimeState.bytesReceived,
        0,
        reason: 'nothing may be counted before the fresh 1A/07 head',
      );

      ble.emitSlice(0, 0x33);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: "Y's first slice after the head",
      );
      expect(c.realtimeState.active, isTrue);
      expect(c.realtimeState.sequenceGaps, 0);

      // A post-head stale tail is indistinguishable from real audio, so it may
      // land in the diagnostic file. It must never turn the take into a
      // complete export, and its 1A0A must not finalize the takeover session.
      ble.emitSlice(1, 0x22);
      ble.emitFileDone();
      await _pump(80);
      expect(
        c.realtimeState.active,
        isTrue,
        reason: 'a stale 1A0A after the head is still ignored in a takeover',
      );
      expect(c.realtimeState.finalizeReason, isNull);
      expect(c.realtimeState.bytesReceived, 320);

      // The session's own next slice keeps landing after the stale one.
      ble.emitSlice(2, 0x33);
      await _until(
        () => c.realtimeState.bytesReceived == 480,
        reason: "Y's own slice after the stale tail",
      );

      // The controller's stop/status path owns the finalize of a
      // takeover-started session (its 1A0A is ignored as a stale tail).
      ble.emitStatus(0, durationSec: 1);
      await _until(
        () => !c.realtimeState.active,
        timeout: const Duration(seconds: 6),
        reason: 'the takeover-started session finalizes',
      );
      expect(
        c.realtimeState.path,
        isNull,
        reason: 'a suspect take must not publish a .opus path',
      );
      expect(c.realtimeState.integritySuspect, isTrue);
      final fileY = _export(y);
      expect(
        await fileY.exists(),
        isFalse,
        reason: 'a suspect take must never keep the .opus name',
      );
      final incomplete = File('${fileY.path}.incomplete');
      expect(
        await incomplete.exists(),
        isTrue,
        reason: 'the bytes stay only as a diagnostic .incomplete file',
      );
      final bytes = await incomplete.readAsBytes();
      expect(bytes.length, 480, reason: 'the diagnostic keeps all three chunks');
      expect(bytes[0], 0xbc);
      expect(
        bytes.sublist(0, 160).skip(1).every((v) => v == 0x33),
        isTrue,
        reason: "Y's own first chunk",
      );
      expect(
        bytes.sublist(160, 320).skip(1).every((v) => v == 0x22),
        isTrue,
        reason: 'the post-head stale chunk is confined to .incomplete',
      );
      expect(
        bytes.sublist(320, 480).skip(1).every((v) => v == 0x33),
        isTrue,
        reason: "Y's own chunk after the stale tail",
      );

      // A suspect takeover must never queue or send a device delete. The
      // device file is the only authoritative copy in this case.
      await _pump(100);
      expect(
        c.pendingDeviceDeleteCount,
        0,
        reason: 'a suspect take is not a delete candidate',
      );
      expect(
        ble.writes.where(
          (f) => _isCmd(f, RxCmd.transportType, RxCmd.deleteId),
        ),
        isEmpty,
        reason: 'no device delete frame may be sent for a suspect take',
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // ── 2b. takeover head barrier (stream-level) ─────────────────────────
  test(
    'endTransportTakeover keeps the head barrier and a stale 1A0A is ignored',
    () async {
      final packets = StreamController<DecodedPacket>.broadcast();
      final writes = <List<int>>[];
      final release = Completer<void>();
      final y = _newFileId();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (frame) async {
          writes.add(List<int>.from(frame));
          if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
            await release.future;
          }
        },
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await stream.dispose();
        await packets.close();
      });

      final token = stream.beginTransportTakeover();
      // Ending the slice-drop scope must not release the head barrier: it is
      // bound to the start below, which has not consumed it yet.
      stream.endTransportTakeover(token);
      final starting = stream.startForFile(y, takeoverToken: token);
      await _until(
        () => writes.any(
          (f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId),
        ),
        reason: 'the takeover 1A07 is on the wire (gated)',
      );

      // While the start is in flight and the barrier is still active, a fresh
      // 1A06 for another file plus a slice must be ignored: neither may change
      // the announced target nor park bytes for replay.
      final other = _newFileId();
      packets.add(_transportStatus(other));
      packets.add(_slice(0, 0x21));
      await _pump(40);
      expect(
        stream.state.bytesReceived,
        0,
        reason: 'a barrier-period 1A06/slice burst is not accepted',
      );

      if (!release.isCompleted) release.complete();
      await starting;
      expect(stream.state.active, isTrue);
      expect(
        stream.state.fileId,
        y,
        reason: 'the barrier-period 1A06 must not replace the target',
      );
      expect(
        stream.state.integritySuspect,
        isTrue,
        reason: 'a takeover-started session is never a complete take',
      );

      // A stale pull tail (slice + done) arrives after the live start but
      // before its own 1A/07 head: both must be rejected.
      packets.add(_slice(0, 0x22));
      packets.add(_packet(RxCmd.transportType, RxCmd.fileDoneId));
      await _pump(50);
      expect(
        stream.state.bytesReceived,
        0,
        reason: 'no slice may be accepted before the fresh 1A07 head',
      );
      expect(
        stream.state.finalizeReason,
        isNull,
        reason: '1A0A must not finalize a takeover-started session',
      );
      expect(stream.state.integritySuspect, isTrue);

      // The matching short head is the transport boundary; from here slices
      // belong to this session.
      packets.add(_shortHead(y));
      await _pump();
      packets.add(_slice(0, 0x33));
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: "Y's slice after the head boundary",
      );
      await stream.stop();

      final fileY = _export(y);
      expect(
        await fileY.exists(),
        isFalse,
        reason: 'a suspect take never keeps the .opus name',
      );
      final bytes = await File('${fileY.path}.incomplete').readAsBytes();
      expect(bytes.length, 160);
      expect(bytes.first, 0xbc);
      expect(bytes.skip(1).every((v) => v == 0x33), isTrue);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 2b-1. plaintext head-boundary timeout ────────────────────────────
  test(
    'a takeover with no 1A07 head falls back to plaintext as suspect',
    () async {
      final packets = StreamController<DecodedPacket>.broadcast();
      final y = _newFileId();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
        headBoundaryTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      final token = stream.beginTransportTakeover();
      await stream.startForFile(y, takeoverToken: token);
      expect(stream.state.active, isTrue);

      // Before the timeout a slice is a stale tail and must not be written.
      packets.add(_slice(0, 0x22));
      await _pump(30);
      expect(stream.state.bytesReceived, 0);
      expect(stream.state.integritySuspect, isTrue);

      // Past the timeout the plaintext live-mic fallback accepts 0xbc slices,
      // but the take stays suspect forever.
      await _pump(100);
      packets.add(_slice(0, 0x33));
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: 'the plaintext fallback accepts a live-mic slice',
      );
      expect(stream.state.integritySuspect, isTrue);

      await stream.stop();
      final fileY = _export(y);
      expect(
        await fileY.exists(),
        isFalse,
        reason: 'a fallback take is never published as a complete .opus',
      );
      final incomplete = File('${fileY.path}.incomplete');
      expect(await incomplete.exists(), isTrue);
      final bytes = await incomplete.readAsBytes();
      expect(bytes.length, 160);
      expect(bytes.first, 0xbc);
      expect(bytes.skip(1).every((v) => v == 0x33), isTrue);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 2b-2. keyed head-boundary timeout ────────────────────────────────
  test(
    'a keyed takeover with no fresh head keeps dropping slices after timeout',
    () async {
      final packets = StreamController<DecodedPacket>.broadcast();
      final crypto = _sessionCrypto();
      final fileId = _newFileId();
      final fileKey = _bytes(0x70, 32);
      final nonce = _bytes(0x80, 16);
      final sessionNonce = _bytes(0x90, 16);
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        headBoundaryTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      // First session persists the file key and writes one frame.
      await stream.startForFile(fileId);
      packets.add(
        _fileHeadPacket(
          fileId: fileId,
          fileSize: 0,
          crypto: crypto,
          fileKey: fileKey,
          nonce: nonce,
          sessionNonce: sessionNonce,
        ),
      );
      await _pump(60);
      final plain0 = _plainFrame(0);
      packets.add(
        _encryptedSlice(0, plain0, fileKey: fileKey, nonce: nonce),
      );
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: 'the first keyed slice is written',
      );
      await stream.stop();
      expect(
        crypto.hasFileDecryptor('$fileId'),
        isFalse,
        reason: 'finalize clears the in-memory file decryptor',
      );

      // Resume the same file under a takeover. The sink restores the key, but
      // the head barrier still requires a fresh 1A07 boundary.
      final token = stream.beginTransportTakeover();
      await stream.startForFile(fileId, takeoverToken: token);
      expect(stream.state.bytesReceived, 160);
      expect(
        crypto.hasFileDecryptor('$fileId'),
        isTrue,
        reason: 'the resumed sink restores the persisted file key',
      );

      final plain1 = _plainFrame(1);
      packets.add(
        _encryptedSlice(1, plain1, fileKey: fileKey, nonce: nonce),
      );
      await _pump(30);
      expect(stream.state.bytesReceived, 160);

      // With a key but no fresh head the timeout must keep dropping: accepting
      // the restored key would make a stale transport tail look like audio.
      await _pump(100);
      packets.add(
        _encryptedSlice(1, plain1, fileKey: fileKey, nonce: nonce),
      );
      await _pump(40);
      expect(
        stream.state.bytesReceived,
        160,
        reason: 'keyed timeout keeps dropping slices without a fresh head',
      );
      expect(stream.state.integritySuspect, isTrue);

      // A fresh keyed head is the transport boundary; only now is audio kept.
      packets.add(
        _fileHeadPacket(
          fileId: fileId,
          fileSize: 0,
          crypto: crypto,
          fileKey: fileKey,
          nonce: nonce,
          sessionNonce: sessionNonce,
        ),
      );
      await _pump(50);
      packets.add(
        _encryptedSlice(1, plain1, fileKey: fileKey, nonce: nonce),
      );
      await _until(
        () => stream.state.bytesReceived == 320,
        reason: 'the fresh keyed head clears the barrier',
      );
      expect(stream.state.sequenceGaps, 0);
      await stream.stop();

      final fileY = _export(fileId);
      expect(await fileY.exists(), isFalse);
      final bytes = await File('${fileY.path}.incomplete').readAsBytes();
      expect(bytes.length, 320);
      expect(bytes.sublist(0, 160), plain0);
      expect(bytes.sublist(160), plain1);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 2b-3. cancelled takeover must not leak its barrier ───────────────
  test(
    'a cancelled takeover does not block a later unrelated start',
    () async {
      final packets = StreamController<DecodedPacket>.broadcast();
      final writes = <List<int>>[];
      final release = Completer<void>();
      final y = _newFileId();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (frame) async {
          writes.add(List<int>.from(frame));
          if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
            await release.future;
          }
        },
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await stream.dispose();
        await packets.close();
      });

      final token = stream.beginTransportTakeover();
      stream.cancelTransportTakeover(token);

      // Start a normal live session and hold its 1A07 write open. A slice that
      // races the start must still be buffered for replay; a leaked pending
      // takeover barrier would make _admitPendingSlice reject it.
      final starting = stream.startForFile(y);
      await _until(
        () => writes.any(
          (f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId),
        ),
        reason: 'the normal 1A07 start is on the wire',
      );
      packets.add(_slice(0, 0x44));
      await _pump(30);
      if (!release.isCompleted) release.complete();
      await starting;

      await _until(
        () => stream.state.bytesReceived == 160,
        reason: 'the racing slice is replayed after the start',
      );
      expect(stream.state.active, isTrue);
      expect(
        stream.state.integritySuspect,
        isFalse,
        reason: 'a cancelled takeover must not taint the next live start',
      );
      await stream.stop();
      expect(await _export(y).exists(), isTrue);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 2b-4. takeover stop tail re-arms the settle timer ───────────────
  test(
    'tail slices after status 0 re-arm the takeover settle timer',
    () async {
      final packets = StreamController<DecodedPacket>.broadcast();
      final y = _newFileId();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      final token = stream.beginTransportTakeover();
      await stream.startForFile(y, takeoverToken: token);
      packets.add(_shortHead(y));
      await _pump();
      packets.add(_slice(0, 0x33));
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: 'the first tail slice after the head',
      );

      // The controller's status-0 path arms the 2 s settle timer. A tail slice
      // at 1 s must postpone it, not cancel it: a takeover session has no
      // usable 1A0A, so cancelling would leave it active forever.
      stream.onRecordingStopped();
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      packets.add(_slice(1, 0x33));
      await _until(
        () => stream.state.bytesReceived == 320,
        reason: 'the tail slice is written while the timer is armed',
      );

      // The original 2 s deadline has passed, but the re-armed one has not.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(
        stream.state.active,
        isTrue,
        reason: 'the tail slice must reset the settle timer',
      );

      await _until(
        () => !stream.state.active,
        timeout: const Duration(seconds: 4),
        reason: 'the takeover session finalizes after the last tail slice',
      );
      expect(stream.state.finalizeReason, 'recording_stopped');
      expect(stream.state.path, isNull);
      expect(stream.state.integritySuspect, isTrue);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 2c. normal pull completion ───────────────────────────────────────
  test(
    'a normally completed pull clears the takeover flag for the next take',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      addTearDown(c.dispose);
      final x = _newFileId();
      final y = _newFileId();
      final xFile = OfflineFileEntry(
        fileId: x,
        sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
      );

      unawaited(c.downloadFileOverBle(xFile));
      await _until(
        () => ble.startFramesFor(x).isNotEmpty,
        reason: 'the offline pull sent 1A/07 for $x',
      );
      // A complete pull: short head, three contiguous frames, 1A0A.
      ble.emitShortHead(x);
      ble.emitSlice(0, 0x11);
      ble.emitSlice(1, 0x12);
      ble.emitSlice(2, 0x13);
      ble.emitFileDone();
      await _until(
        () => c.downloadingFileId == null,
        timeout: const Duration(seconds: 10),
        reason: 'the pull completes normally',
      );
      expect(
        ble.writes.where((f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId)),
        isEmpty,
        reason: 'a clean pull needs no takeover',
      );

      ble.emitRecordStatus(y);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == y,
        timeout: const Duration(seconds: 10),
        reason: 'the live session for $y',
      );
      expect(
        ble.writes.where((f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId)),
        isEmpty,
        reason: 'a live start after a clean pull must not stop the transport',
      );
      expect(
        c.realtimeState.integritySuspect,
        isFalse,
        reason: 'no takeover, no head barrier, no suspect state',
      );

      // No head is needed: this is the ordinary live start path.
      ble.emitSlice(0, 0x33);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: "Y's own slice",
      );
      ble.emitStatus(0, durationSec: 1);
      await _until(
        () => !c.realtimeState.active,
        timeout: const Duration(seconds: 6),
        reason: 'Y finalizes',
      );
      final fileY = _export(y);
      expect(await fileY.exists(), isTrue, reason: 'Y.opus is a complete take');
      expect(
        await File('${fileY.path}.incomplete').exists(),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  // ── 2d. 1A/11 tombstoned while queued ────────────────────────────────
  test(
    'a stop tombstone-cancels a queued 1A/11 and keeps the takeover sticky',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      addTearDown(c.dispose);
      final x = _newFileId();
      final y = _newFileId();

      // Hold the pull in its directory probe (before any wire write) so the
      // wire stays free for the App start: a pull started on top of a live
      // take is refused, and a start queued behind the gated 1A/07 would miss
      // its interactive deadline. The take must be App-owned because the user
      // stops it below and a device-key take is read-only.
      final dirGate = Completer<void>();
      final dirEntered = Completer<void>();
      var firstCall = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async {
              if (firstCall) {
                firstCall = false;
                if (!dirEntered.isCompleted) dirEntered.complete();
                await dirGate.future;
              }
              return _root.path;
            },
          );
      ble.blockStartFor(x);
      unawaited(
        c.downloadFileOverBle(
          OfflineFileEntry(
            fileId: x,
            sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
          ),
        ),
      );
      await dirEntered.future.timeout(const Duration(seconds: 4));

      // The App starts the take while the wire is still free: the probe and
      // the 01 pass. Releasing the directory gate then puts the pull's gated
      // 1A/07 on the wire. The takeover can only submit its 1A/11 after the
      // controller's 2 s wait for the abandoned pull; that frame then waits
      // behind this in-flight write.
      expect(await c.startRecord(), isTrue);
      dirGate.complete();
      await _until(
        () => ble.startFramesFor(x).isNotEmpty,
        reason: 'the pull 1A/07 is on the wire (gated)',
      );

      ble.emitRecordStatus(y);
      await _pump(2600);
      // The user stops the take while 1A/11 is still queued. The stop bumps
      // the live-start generation, so the queued frame must be tombstoned.
      final stopping = c.stopRecord();
      await _pump(50);
      ble.releaseStartFor(x);
      await stopping;
      await _pump(300);

      final pullIndex = ble.writes.indexWhere(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == x,
      );
      expect(pullIndex, greaterThanOrEqualTo(0));
      expect(
        ble.writes.where(
          (f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId),
        ),
        isEmpty,
        reason:
            'the queued 1A/11 was tombstoned (WireWriteCancelled), so it never '
            'reached the wire',
      );
      expect(
        ble.startFramesFor(y),
        isEmpty,
        reason: 'a tombstoned 1A/11 must not fall through to a live start',
      );
      expect(c.realtimeState.active, isFalse);

      // The transport was never proven drained, so the sticky flag stays true:
      // the next live request performs the stop/drain takeover again, and this
      // time its 1A/11 is written.
      final takeoversBeforeRetry = ble.writes
          .where((f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId))
          .length;
      expect(takeoversBeforeRetry, 0);
      ble.emitRecordStatus(y);
      await _until(
        () => ble.startFramesFor(y).isNotEmpty,
        timeout: const Duration(seconds: 10),
        reason: 'a later live start retries the takeover',
      );
      expect(
        ble.writes.where(
          (f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId),
        ).length,
        1,
        reason: 'the retry wrote its own 1A/11 (the first was tombstoned)',
      );
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  // ── 2e. pull cancelled before onTransportStart ──────────────────────
  test(
    'a pull cancelled before onTransportStart never writes its 1A/07',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      addTearDown(c.dispose);
      final x = _newFileId();
      final y = _newFileId();

      // Hold the pull in its directory probe: this is before
      // `onTransportStart`, so `_pullTransportMayBeLive` is still false and a
      // sticky-only takeover decision cannot see it.
      final dirGate = Completer<void>();
      final dirEntered = Completer<void>();
      var firstCall = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async {
              if (firstCall) {
                firstCall = false;
                if (!dirEntered.isCompleted) dirEntered.complete();
                await dirGate.future;
              }
              return _root.path;
            },
          );

      unawaited(
        c.downloadFileOverBle(
          OfflineFileEntry(
            fileId: x,
            sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
          ),
        ),
      );
      await dirEntered.future.timeout(const Duration(seconds: 4));
      expect(
        ble.startFramesFor(x),
        isEmpty,
        reason: 'the pull is still opening its part file',
      );

      ble.emitRecordStatus(y);
      await _until(
        () => ble.startFramesFor(y).isNotEmpty,
        timeout: const Duration(seconds: 10),
        reason: 'the live 1A/07 for $y',
      );
      expect(
        ble.startFramesFor(x),
        isEmpty,
        reason: 'the live start must not wait for the pull 1A/07',
      );
      // A pull was in flight, so the conservative takeover ran: 1A/11 before
      // the live 1A/07 and a head barrier for the release window.
      final stopIndex = ble.writes.indexWhere(
        (f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId),
      );
      final liveIndex = ble.writes.indexWhere(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == y,
      );
      expect(stopIndex, greaterThanOrEqualTo(0));
      expect(liveIndex, greaterThan(stopIndex));

      // Release the pull after the live start. Its generation is stale, so it
      // must abandon before submitting its 1A/07 — no old transport may be
      // re-opened behind the live one.
      dirGate.complete();
      await _pump(300);
      expect(
        ble.startFramesFor(x),
        isEmpty,
        reason: 'a pre-write cancelled pull never reaches the wire',
      );

      // A stale tail that was already queued on the device must not be
      // written into the live export nor finalize it: the takeover session
      // ignores both until its own head arrives.
      ble.emitShortHead(x);
      ble.emitSlice(0, 0x22);
      ble.emitFileDone();
      await _pump(100);
      expect(c.realtimeState.active, isTrue);
      expect(c.realtimeState.bytesReceived, 0);
      expect(
        c.realtimeState.finalizeReason,
        isNull,
        reason: "the pull's 1A/0A must not finalize the live take",
      );
      expect(c.realtimeState.integritySuspect, isTrue);

      ble.emitShortHead(y);
      await _pump();
      ble.emitSlice(0, 0x33);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: "Y's own slice after its head",
      );
      ble.emitStatus(0, durationSec: 1);
      await _until(
        () => !c.realtimeState.active,
        timeout: const Duration(seconds: 6),
        reason: 'the takeover session finalizes',
      );
      final fileY = _export(y);
      expect(
        await fileY.exists(),
        isFalse,
        reason: 'the stale tail may only live in the diagnostic file',
      );
      final bytes = await File('${fileY.path}.incomplete').readAsBytes();
      expect(bytes.length, 160);
      expect(bytes.first, 0xbc);
      expect(bytes.skip(1).every((v) => v == 0x33), isTrue);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  // ── 2f. manual pull while a live start is in flight ─────────────────
  test(
    'a manual pull cannot start behind an in-flight live start',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      addTearDown(c.dispose);
      final x = _newFileId();
      final y = _newFileId();

      ble.blockStartFor(y);
      ble.emitRecordStatus(y);
      await _until(
        () => ble.startFramesFor(y).isNotEmpty,
        reason: 'the live 1A/07 is in flight',
      );
      // `realtimeState.active` is not published until the 1A/07 completes, so
      // this is exactly the window in which a manual download could slip in.
      expect(c.realtimeState.active, isFalse);

      await c.downloadFileOverBle(
        OfflineFileEntry(
          fileId: x,
          sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
        ),
      );
      expect(c.downloadingFileId, isNull);

      ble.releaseStartFor(y);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == y,
        reason: 'the live session goes active',
      );
      await _pump(200);
      expect(
        ble.startFramesFor(x),
        isEmpty,
        reason: 'a pull must not open a second transport behind the live one',
      );
      ble.emitSlice(0, 0x33);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: "Y's own slice",
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 3. pause timer vs in-flight start ────────────────────────────────
  test(
    'a resume during an in-flight start disarms the pause finalize timer',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      addTearDown(c.dispose);
      final a = _newFileId();
      addTearDown(() => ble.releaseStartFor(a));

      ble.blockStartFor(a);
      // The take is App-owned: a device-key take is read-only, so the resume
      // below would be refused.
      expect(await c.startRecord(), isTrue);
      // The count below is the resume's `01`, not the start's own `01`.
      ble.writes.clear();
      ble.emitRecordStatus(a);
      await _until(
        () => ble.startFramesFor(a).isNotEmpty,
        reason: "A's start frame is blocked in the write",
      );
      // A post-start announcement admits a slice while A's start is in
      // flight; it is held as pending bytes. The take stays inactive, but it
      // has live evidence, which is what confirms the device pause below for
      // an App-owned take.
      ble.emitRecordStatus(a);
      ble.emitSlice(0, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: 'the blocked start holds the slice as pending bytes',
      );
      expect(c.realtimeState.active, isFalse, reason: 'A is still starting');

      // Recording pauses while the start is in flight. The sink is already
      // open, so `onRecordingStopped()` arms its 2 s settle timer.
      ble.emitStatus(2);
      await _until(() => c.recordingPaused, reason: 'A is paused');
      expect(c.recording, isFalse);

      // Resume while A's start is still in flight. The shared wire is strictly
      // FIFO, so `0x18/82 01` is enqueued behind the blocked `1A/07`; release
      // the start it waits on. The resume was still issued during the
      // in-flight start, which is the scenario this test pins.
      final resume = c.resumeRecord();
      await _pump(20);
      ble.releaseStartFor(a);
      await resume;
      expect(c.recording, isTrue, reason: 'the resume re-applied recording');
      expect(c.recordingPaused, isFalse);
      expect(
        ble.countCmd(RxCmd.audioType, RxCmd.audioControlId, const [0x01]),
        1,
        reason: 'resumeRecord wrote 0x18/82 01',
      );

      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == a,
        reason: 'A goes live once the blocked start completes',
      );

      // The timer was armed before the start completed. A successful start for
      // the same file must disarm it.
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(
        c.realtimeState.active,
        isTrue,
        reason: 'the pause timer must not end a take that resumed',
      );
      expect(c.realtimeState.finalizeReason, isNull);

      // The slice admitted before the pause was written once the blocked start
      // completed. Sending it again is a byte-identical retransmit: it must be
      // ignored, so the export below stays at exactly 160 bytes.
      ble.emitSlice(0, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: "A's slice after the resume",
      );
      await _pump(200);
      final fileA = _export(a);
      expect(await fileA.exists(), isTrue, reason: 'A.opus must survive');
      await _expectFileLength(fileA, 160);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // ── Wave 2 regression (Item 12 / C6) ─────────────────────────────────
  test(
    'Item 12: pause->resume within 2 s when resumeCurrentFile returns false finalizes immediately and reopens via listFiles without a 2 s timer killing the stream',
    () async {
      final identityStore = TakeIdentityStore(
        debugFile: File(p.join(_root.path, 'take_identity_item12.json')),
      );
      await identityStore.load();
      addTearDown(identityStore.close);
      final ble = _FakeBle();
      final c = _controller(ble, takeIdentityStore: identityStore);
      addTearDown(c.dispose);
      final a = _newFileId();

      // Start an unkeyed (plaintext) take so resumeCurrentFile() returns false.
      await c.startRecord();
      ble.emitRecordStatus(a);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == a,
        reason: 'take A live',
      );
      ble.emitSlice(0, 0x11);
      await _until(() => c.realtimeState.bytesReceived == 160);

      // Pause and resume immediately (< 2 s). Configure listFiles to return A
      // so the controller reopens A immediately after finalizeForResume().
      ble.emitStatus(2);
      await _until(() => c.recordingPaused, reason: 'take A paused');
      ble.listResponse = {a: 20};
      final startsBefore = ble.startFramesFor(a).length;

      await c.resumeRecord();
      await _until(
        () =>
            c.recording &&
            !c.recordingPaused &&
            c.realtimeState.active &&
            c.realtimeState.fileId == a &&
            ble.startFramesFor(a).length > startsBefore,
        timeout: const Duration(seconds: 4),
        reason: 'finalizeForResume + listFiles reopens A immediately',
      );

      // Wait >2 s to prove no stale 2 s pause settle timer kills the resumed stream.
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(
        c.realtimeState.active,
        isTrue,
        reason: 'stale 2 s pause settle timer must not kill the resumed stream',
      );
      ble.emitSlice(1, 0x22);
      await _until(() => c.realtimeState.bytesReceived == 320);

      // Also verify that if a recording_paused finalize arrives while
      // recording==true, _onRealtimeState re-triggers auto-realtime (listFiles).
      final listWritesBefore = ble.writes
          .where((f) => _isCmd(f, RxCmd.transportTypeAlt, RxCmd.fileListId))
          .length;
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: false,
          fileId: a,
          bytesReceived: 320,
          finalizeReason: 'recording_paused',
          takeToken: c.realtimeState.takeToken,
        ),
      );
      await _until(
        () =>
            ble.writes
                .where((f) => _isCmd(f, RxCmd.transportTypeAlt, RxCmd.fileListId))
                .length >
            listWritesBefore,
        reason: 'recording_paused finalize while recording==true must re-trigger listFiles',
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 4. stale device_info ─────────────────────────────────────────────
  test('a device_info received before the take cannot stop it', () async {
    final ble = _FakeBle()..probeRecording = false;
    final c = _controller(ble);
    addTearDown(c.dispose);
    final b = _newFileId();

    // Prime the cached info so `recordingKnown` is true before the take.
    ble.emitDeviceInfo(recording: false);
    await _pump();
    expect(c.info?.recordingKnown, isTrue);
    expect(c.info?.recording, isFalse);
    // Receive order of an answer requested before the take starts.
    final staleRxSeq = ble.rxSeq;

    await c.startRecord();
    expect(c.recording, isTrue);
    expect(
      ble.countCmd(RxCmd.audioType, RxCmd.audioControlId, const [0x01]),
      1,
    );

    ble.emitRecordStatus(b);
    // The packet listener is attached lazily while the session opens and
    // slices that arrive before the sink exists are dropped, so B must be
    // live before its slices are injected.
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == b,
      reason: 'B is live before its slices are sent',
    );
    ble.emitSlice(0, 0x11);
    ble.emitSlice(1, 0x11);
    await _until(
      () => c.realtimeState.bytesReceived == 320,
      reason: 'B received its two slices',
    );

    // The 15 s battery poll was sent before the take began; its answer is
    // received (rxSeq taken) before the take too.
    ble.emitDeviceInfo(recording: false, rxSeq: staleRxSeq);
    await _pump(30);
    expect(
      c.recording,
      isTrue,
      reason: 'a stale device_info must not stop the new take',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.info?.recording, isTrue, reason: "the UI bit stays on B's state");

    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(c.realtimeState.active, isTrue, reason: "B's stream must stay live");
    expect(c.realtimeState.fileId, b);
    expect(c.realtimeState.finalizeReason, isNull);

    // A response received after the take started still applies.
    ble.emitDeviceInfo(recording: false);
    await _until(
      () => !c.recording,
      reason: 'a fresh device_info still stops the take',
    );
  }, timeout: const Timeout(Duration(seconds: 30)));

  // ── 5. late status 2 ─────────────────────────────────────────────────
  test(
    'a late status 2 from the previous take cannot pause the new one',
    () async {
      final ble = _FakeBle()..probeRecording = false;
      final c = _controller(ble);
      addTearDown(c.dispose);
      final a = _newFileId();
      final b = _newFileId();

      // Take A is App-owned, then paused through the App's own command.
      await c.startRecord();
      ble.emitRecordStatus(a);
      ble.emitSlice(0, 0x11);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == a,
        reason: 'A is live',
      );
      await c.pauseRecord();
      await _until(() => c.recordingPaused, reason: 'A is paused');
      expect(c.recording, isFalse);
      // The 2 s settle final holds A's 160 B.
      await _until(
        () => !c.realtimeState.active,
        timeout: const Duration(seconds: 6),
        reason: "A's pause settle final",
      );

      // A's real stop clears the paused lock.
      ble.emitStatus(0, durationSec: 3);
      await _until(() => !c.recordingPaused, reason: 'A is stopped');
      expect(c.recording, isFalse);

      // A new, device-key take B.
      ble.emitRecordStatus(b);
      ble.emitSlice(0, 0x11);
      await _until(
        () =>
            c.recording &&
            c.realtimeState.active &&
            c.realtimeState.fileId == b,
        reason: 'B is live',
      );

      // A duplicate/late pause frame that belongs to A (0x18/82 carries no
      // file id).
      ble.emitStatus(2);
      await _pump(30);
      expect(c.recording, isTrue, reason: "a late status 2 must not stop B");
      expect(c.recordingPaused, isFalse, reason: 'B must not be marked paused');

      // B keeps streaming, so a pause claim can never be confirmed.
      ble.emitSlice(1, 0x11);
      ble.emitSlice(2, 0x11);
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(c.recording, isTrue, reason: 'B must still be recording');
      expect(
        c.realtimeState.active,
        isTrue,
        reason: "B's stream must stay live",
      );
      expect(c.realtimeState.fileId, b);
      expect(c.realtimeState.bytesReceived, 480);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  // ── 6. stop fallback vs next take ────────────────────────────────────
  test('the stop fallback must not stop the next device take', () async {
    final ble = _FakeBle()..probeRecording = false;
    final c = _controller(ble);
    addTearDown(c.dispose);
    final a = _newFileId();
    final b = _newFileId();

    await c.startRecord();
    ble.emitRecordStatus(a);
    ble.emitSlice(0, 0x11);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == a,
      reason: 'A is live',
    );

    // The device never answers the App stop with status 0, so the 2 s
    // fallback is armed.
    await c.stopRecord();
    expect(c.recording, isTrue, reason: 'no status 0 was received yet');

    // The user starts a new take on the device before the fallback fires.
    ble.emitRecordStatus(b);
    ble.emitSlice(0, 0x22);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == b,
      timeout: const Duration(seconds: 6),
      reason: 'B is live (A switched)',
    );

    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(
      c.recording,
      isTrue,
      reason: "A's stop fallback must not stop take B",
    );
    expect(c.realtimeState.active, isTrue, reason: "B's stream must stay live");
    expect(c.realtimeState.fileId, b);

    ble.emitSlice(1, 0x22);
    await _until(
      () => c.realtimeState.bytesReceived == 320,
      reason: "B's slices keep landing in B.opus",
    );
    await _pump(200);
    final fileB = _export(b);
    expect(await fileB.exists(), isTrue, reason: 'B.opus must exist');
    await _expectFileLength(fileB, 320);
  }, timeout: const Timeout(Duration(seconds: 40)));

  // ── 7a. ECDH gate (ordering) ─────────────────────────────────────────
  test('the live start waits for the ECDH handshake', () async {
    final ble = _FakeBle();
    final c = _controller(ble, encryptReady: false);
    addTearDown(c.dispose);
    final x = _newFileId();

    ble.emitRecordStatus(x);
    await _until(
      () => ble.startFramesFor(x).isNotEmpty,
      timeout: const Duration(seconds: 8),
      reason: 'the live 1A/07 for $x',
    );
    final keyIndex = ble.writes.indexWhere(
      (f) => _isCmd(f, RxCmd.encryptType, RxCmd.encryptHandshakeId),
    );
    final startIndex = ble.writes.indexWhere(
      (f) =>
          _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
          _frameFileId(f) == x,
    );
    expect(
      keyIndex,
      isNot(-1),
      reason: 'the App must send its ECDH public key before streaming',
    );
    expect(
      keyIndex,
      lessThan(startIndex),
      reason: '1A/07 must not precede the handshake',
    );
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == x,
      reason: 'the session opens once the handshake succeeded',
    );
    expect(c.encryptReady, isTrue);
  }, timeout: const Timeout(Duration(seconds: 30)));

  // ── 7b. ECDH gate (failure) ──────────────────────────────────────────
  test('a failed ECDH handshake must not open a live session', () async {
    final ble = _FakeBle()..handshakeMismatch = true;
    final c = _controller(ble, encryptReady: false);
    addTearDown(c.dispose);
    final x = _newFileId();

    ble.emitRecordStatus(x);
    // A failed handshake (or an intentional abort) must finish well before
    // this window: the pull drain is 500 ms and the fake answers at once.
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(
      ble.writes.where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId)),
      isEmpty,
      reason: 'no live start without a device session',
    );
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.fileId, isNull);
    expect(c.encryptReady, isFalse);
  }, timeout: const Timeout(Duration(seconds: 20)));

  // ── 8. live take → offline pull → 1A06 ───────────────────────────────
  test(
    'a live take followed by an offline pull cannot pollute or finalize '
    'the next take',
    () async {
      final ble = _FakeBle()..probeRecording = false;
      final c = _controller(ble);
      addTearDown(c.dispose);
      final a = _newFileId();
      final x = _newFileId();
      final y = _newFileId();

      // Take A is live *first*, so the realtime packet subscription exists
      // before the 1A/06 for Y. A fresh controller (the old test) never
      // attached it, so the pull tail was never delivered to the stream.
      ble.emitRecordStatus(a);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == a,
        reason: 'A is live',
      );
      ble.emitSlice(0, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: "A's first slice",
      );
      // A's own 1A/0A closes the take. The packet subscription stays attached.
      ble.emitFileDone();
      await _until(
        () =>
            !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
        reason: 'A finalized by its 1A/0A',
      );
      // Confirm the take ended so the controller allows a download again.
      ble.emitStatus(0, durationSec: 1);
      await _until(() => !c.recording, reason: 'the take is stopped');
      await _until(
        () => !c.fileProcessingBusy,
        timeout: const Duration(seconds: 6),
        reason: "A's local conversion settles",
      );

      // An offline pull for an older file starts while no take is live.
      unawaited(
        c.downloadFileOverBle(
          OfflineFileEntry(
            fileId: x,
            sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
          ),
        ),
      );
      await _until(
        () => ble.startFramesFor(x).isNotEmpty,
        timeout: const Duration(seconds: 8),
        reason: 'the offline pull sent 1A/07 for $x',
      );

      // The next live take is announced while the pull owns the transport.
      // The tail is injected before Y's 1A/07 can be written (the device
      // cannot answer a start it has not received), so it can only belong to
      // the abandoned pull. The stream is listening (A attached it) and must
      // drop it, not hold it for Y.
      ble.emitRecordStatus(y);
      ble.emitSlice(0, 0x22);
      ble.emitFileDone();

      await _until(
        () => ble.startFramesFor(y).isNotEmpty,
        timeout: const Duration(seconds: 10),
        reason: 'the live 1A/07 for $y after the pull is stopped and drained',
      );
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == y,
        reason: 'the live session for $y',
      );
      expect(
        c.realtimeState.finalizeReason,
        isNull,
        reason: "the pull's 1A/0A must not finalize the new take",
      );
      expect(
        c.realtimeState.bytesReceived,
        0,
        reason: "the pull tail must not count as Y's audio",
      );

      // The takeover start requires Y's own 1A/07 head. Only after it may the
      // live slice be trusted; the session stays suspect either way.
      ble.emitShortHead(y);
      await _pump();
      expect(c.realtimeState.integritySuspect, isTrue);
      expect(
        c.realtimeState.bytesReceived,
        0,
        reason: 'nothing may be counted before the fresh 1A/07 head',
      );

      ble.emitSlice(0, 0x33);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: "Y's first own slice after the head",
      );
      expect(c.realtimeState.active, isTrue);
      expect(c.realtimeState.sequenceGaps, 0);

      // A stale 1A0A (or the controller's stop) must not turn this suspect
      // take into a complete `.opus`.
      ble.emitFileDone();
      await _pump(100);
      expect(
        c.realtimeState.finalizeReason,
        isNull,
        reason: 'a takeover-started session ignores 1A0A',
      );
      ble.emitStatus(0, durationSec: 1);
      await _until(
        () => !c.realtimeState.active,
        timeout: const Duration(seconds: 6),
        reason: 'the takeover-started session finalizes on the stop path',
      );
      expect(c.realtimeState.path, isNull);
      expect(c.realtimeState.integritySuspect, isTrue);
      final fileY = _export(y);
      expect(
        await fileY.exists(),
        isFalse,
        reason: 'Y.opus must not survive a suspect finalize',
      );
      final yBytes = await File('${fileY.path}.incomplete').readAsBytes();
      expect(
        yBytes.length,
        160,
        reason: "only Y's own slice may be exported",
      );
      expect(yBytes.first, 0xbc);
      expect(
        yBytes.skip(1).every((v) => v == 0x33),
        isTrue,
        reason: "the pull's stale slice must not be appended to Y's export",
      );
      expect(
        await _export(a).length(),
        160,
        reason: "A's export must not change after it finalized",
      );
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  // ── 9. pending slices after stop ─────────────────────────────────────
  test(
    'a pull-tail burst after stop is not replayed into the next session',
    () async {
      final packets = StreamController<DecodedPacket>.broadcast();
      final y = _newFileId();
      // Hold the directory probe open so the start is still "announced" but
      // has not opened its sink; this is the window in which slices are
      // buffered for replay.
      final openGate = Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async {
              await openGate.future;
              return _root.path;
            },
          );
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        if (!openGate.isCompleted) openGate.complete();
        await stream.dispose();
        await packets.close();
      });

      final announced = stream.startForFile(y);
      await _pump(30);
      expect(stream.state.active, isFalse, reason: 'the sink is still opening');

      // Stop/cancel wins. The device can still drain the previous transport
      // after this; those frames carry no file id and must not be parked
      // under the aborted start.
      await stream.stop();
      packets.add(_slice(0, 0x22));
      packets.add(_packet(RxCmd.transportType, RxCmd.fileDoneId));
      await _pump(30);

      openGate.complete();
      await announced;
      expect(stream.state.active, isFalse, reason: 'the stopped start is dead');

      // A later, fresh start for the same file must not resurrect that tail.
      await stream.startForFile(y);
      await _until(
        () => stream.state.active && stream.state.fileId == y,
        reason: 'the fresh session for $y',
      );
      expect(
        stream.state.bytesReceived,
        0,
        reason: 'the post-stop pull tail must not be replayed into Y.opus',
      );
      final yFile = _export(y);
      expect(
        await yFile.exists() ? await yFile.length() : 0,
        0,
        reason: 'no stale bytes may be flushed into the new export',
      );

      packets.add(_slice(0, 0x33));
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: "only Y's own slice is accepted",
      );
      expect(stream.state.sequenceGaps, 0);
      await stream.stop();

      final bytes = await _export(y).readAsBytes();
      expect(bytes.length, 160);
      expect(bytes.first, 0xbc);
      expect(
        bytes.skip(1).every((v) => v == 0x33),
        isTrue,
        reason: "the stale 0x22 burst must not be in the export",
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── 10a. start failure with a newer pending file ─────────────────────
  test('a failed start hands off to the newer pending file', () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final failA = Completer<void>();
    final a = _newFileId();
    final b = _newFileId();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(frame) == a) {
          await failA.future;
          throw StateError('device refused the A transport');
        }
      },
      crypto: DeviceCrypto(),
    );
    final states = <RealtimeStreamState>[];
    final statesSub = stream.stateStream.listen(states.add);
    addTearDown(() async {
      if (!failA.isCompleted) failA.complete();
      await statesSub.cancel();
      await stream.dispose();
      await packets.close();
    });

    final startA = stream.startForFile(a);
    await _until(
      () => writes.any(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == a,
      ),
      reason: "A's 1A/07 is in flight",
    );
    // `1A/06` only announces the newer file; the controller is the single
    // owner of starts. Request B while A's `1A/07` is still in flight: the
    // request must be queued, not dropped.
    packets.add(_transportStatus(b));
    unawaited(stream.startForFile(b));
    await _pump(30);
    expect(
      writes.where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == b,
      ),
      isEmpty,
      reason: 'B waits for the in-flight A to settle',
    );

    failA.complete();
    // The failed A must not surface as an unhandled error when B is queued.
    await startA;

    await _until(
      () => stream.state.active && stream.state.fileId == b,
      reason: 'the newer pending file B starts after A fails',
    );
    final startIds = writes
        .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId))
        .map(_frameFileId)
        .toList();
    expect(startIds, containsAllInOrder([a, b]));
    expect(
      states.where((s) => s.finalizeReason == 'start_failed'),
      isEmpty,
      reason: 'a start that hands off to B must not report start_failed',
    );
    expect(
      await _export(a).exists(),
      isFalse,
      reason: 'the failed/empty A export must be removed',
    );

    packets.add(_slice(0, 0x33));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: "B receives its own slice",
    );
    await stream.stop();
    final bBytes = await _export(b).readAsBytes();
    expect(bBytes.length, 160);
    expect(bBytes.first, 0xbc);
    expect(bBytes.skip(1).every((v) => v == 0x33), isTrue);
  }, timeout: const Timeout(Duration(seconds: 20)));

  // ── 10b. stop while a start is in flight ─────────────────────────────
  test('a stop during an in-flight start clears the pending file', () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final releaseA = Completer<void>();
    final a = _newFileId();
    final b = _newFileId();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(frame) == a) {
          await releaseA.future;
        }
      },
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      if (!releaseA.isCompleted) releaseA.complete();
      await stream.dispose();
      await packets.close();
    });

    final startA = stream.startForFile(a);
    await _until(
      () => writes.any(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == a,
      ),
      reason: "A's 1A/07 is in flight",
    );
    // A newer request is queued behind A; the user then stops.
    packets.add(_transportStatus(b));
    unawaited(stream.startForFile(b));
    await _pump(30);

    await stream.stop();
    expect(stream.state.active, isFalse);

    releaseA.complete();
    await startA;

    expect(
      writes.where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == b,
      ),
      isEmpty,
      reason: 'stop must clear the queued B start',
    );
    expect(stream.state.active, isFalse, reason: 'A must never go live');
    expect(stream.state.fileId, isNull);
    expect(stream.state.finalizeReason, 'stop');

    packets.add(_slice(0, 0x33));
    packets.add(_packet(RxCmd.transportType, RxCmd.fileDoneId));
    await _pump(50);
    expect(stream.state.active, isFalse);
    expect(
      await _export(b).exists(),
      isFalse,
      reason: 'the cleared B must not open an export',
    );
  }, timeout: const Timeout(Duration(seconds: 20)));

  // ── 11. real 1A07 head with fileSize=0 ───────────────────────────────
  test('a real 97-byte 1A07 head with fileSize 0 decrypts growing slices',
      () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _sessionCrypto();
    final frames = <Uint8List>[];
    final fileId = _newFileId();
    final fileKey = _bytes(0x10, 32);
    final nonce = _bytes(0x20, 16);
    final sessionNonce = _bytes(0x30, 16);
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: crypto,
      onDecryptedFrame: frames.add,
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
    });

    await stream.startForFile(fileId);
    final head = _fileHeadPacket(
      fileId: fileId,
      fileSize: 0,
      crypto: crypto,
      fileKey: fileKey,
      nonce: nonce,
      sessionNonce: sessionNonce,
    );
    expect(head.raw.length, 97, reason: 'the encrypted head is 97 bytes');
    packets.add(head);
    await _pump(80);

    final plain0 = _plainFrame(0);
    final plain1 = _plainFrame(1);
    packets.add(_encryptedSlice(0, plain0, fileKey: fileKey, nonce: nonce));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the first keyed slice is decrypted and kept',
    );
    packets.add(_encryptedSlice(1, plain1, fileKey: fileKey, nonce: nonce));
    await _until(
      () => stream.state.bytesReceived == 320,
      reason: 'a growing file (fileSize=0) keeps accepting slices',
    );
    expect(stream.state.sequenceGaps, 0);
    expect(frames, hasLength(2));
    expect(frames[0], plain0);
    expect(frames[1], plain1);

    await stream.stop();
    final bytes = await _export(fileId).readAsBytes();
    expect(bytes.length, 320);
    expect(bytes.sublist(0, 160), plain0);
    expect(bytes.sublist(160), plain1);
  }, timeout: const Timeout(Duration(seconds: 20)));

  // ── 12. pause finalize → resume without a new head ───────────────────
  test('a keyed slice after a 2 s pause finalize still decrypts on resume',
      () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _sessionCrypto();
    final fileId = _newFileId();
    final fileKey = _bytes(0x40, 32);
    final nonce = _bytes(0x50, 16);
    final sessionNonce = _bytes(0x60, 16);
    const takeToken = 700012;
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: crypto,
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: takeToken,
    );
    expect(stream.state.takeToken, takeToken);
    packets.add(
      _fileHeadPacket(
        fileId: fileId,
        fileSize: 0,
        crypto: crypto,
        fileKey: fileKey,
        nonce: nonce,
        sessionNonce: sessionNonce,
      ),
    );
    await _pump(80);

    final plain0 = _plainFrame(0);
    final plain1 = _plainFrame(1);
    packets.add(_encryptedSlice(0, plain0, fileKey: fileKey, nonce: nonce));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the first keyed slice is written',
    );

    // Pause settle finalizes the same file after 2 s and drops the in-memory
    // decryptor.
    final settled = stream.stateStream.firstWhere(
      (s) => !s.active && s.finalizeReason == 'recording_stopped',
    );
    stream.onRecordingStopped();
    final finalState = await settled.timeout(const Duration(seconds: 6));
    expect(finalState.fileId, fileId);
    expect(finalState.bytesReceived, 160);
    expect(finalState.takeToken, takeToken);
    expect(finalState.resumedSession, isFalse);
    expect(
      crypto.hasFileDecryptor('$fileId'),
      isFalse,
      reason: 'finalize clears the in-memory file decryptor',
    );

    // Resume the same take. The device does not resend a 1A/07 head, so the
    // key must come back from the persisted material.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: takeToken,
    );
    await _until(
      () => stream.state.active && stream.state.fileId == fileId,
      reason: 'the resumed session is live',
    );
    expect(stream.state.bytesReceived, 160, reason: 'the export is appended');
    expect(stream.state.resumedSession, isTrue);
    expect(stream.state.takeToken, takeToken);
    expect(stream.takeTokenForFile(fileId), takeToken);
    expect(
      crypto.hasFileDecryptor('$fileId'),
      isTrue,
      reason: 'the file key is restored without a new 1A07 head',
    );

    packets.add(_encryptedSlice(1, plain1, fileKey: fileKey, nonce: nonce));
    await _until(
      () => stream.state.bytesReceived == 320,
      reason: 'the keyed slice after the pause is decrypted, not dropped',
    );
    expect(stream.state.sequenceGaps, 0);
    await stream.stop();

    final bytes = await _export(fileId).readAsBytes();
    expect(bytes.length, 320);
    expect(bytes.sublist(0, 160), plain0);
    expect(bytes.sublist(160), plain1);
  }, timeout: const Timeout(Duration(seconds: 20)));

  // ── 13. a resume that cannot prove its take fails closed ─────────────
  test('a keyed resume with another take token quarantines the old file',
      () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _sessionCrypto();
    final fileId = _newFileId();
    final fileKey = _bytes(0x40, 32);
    final nonce = _bytes(0x50, 16);
    final sessionNonce = _bytes(0x60, 16);
    const firstToken = 700013;
    const secondToken = 700014;
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: crypto,
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: firstToken,
    );
    packets.add(
      _fileHeadPacket(
        fileId: fileId,
        fileSize: 0,
        crypto: crypto,
        fileKey: fileKey,
        nonce: nonce,
        sessionNonce: sessionNonce,
      ),
    );
    await _pump(80);
    packets.add(
      _encryptedSlice(0, _plainFrame(0), fileKey: fileKey, nonce: nonce),
    );
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the first take wrote its keyed slice',
    );
    final settled = stream.stateStream.firstWhere(
      (s) => !s.active && s.finalizeReason == 'recording_stopped',
    );
    stream.onRecordingStopped();
    await settled.timeout(const Duration(seconds: 6));
    expect(await _export(fileId).length(), 160);

    // The App start minted a new take (e.g. the user stopped and started
    // again, and the device reused the file id). The promise to append is not
    // provable, so the old take is quarantined instead.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: secondToken,
    );
    final opened = stream.state;
    expect(opened.active, isTrue);
    expect(opened.resumedSession, isFalse);
    expect(opened.bytesReceived, 0);
    expect(opened.takeToken, secondToken);
    expect(opened.quarantinedPath, isNotNull);
    expect(await _export(fileId).length(), 0);
    final quarantined = File(opened.quarantinedPath!);
    expect(await quarantined.length(), 160);
    expect(
      await File('${quarantined.path}.key.json').exists(),
      isTrue,
      reason: 'the quarantined keyed take keeps its file key',
    );
    expect(
      crypto.hasFileDecryptor('$fileId'),
      isFalse,
      reason: 'the new take must not inherit the old in-memory key',
    );
    expect(stream.takeTokenForFile(fileId), secondToken);

    // Even a slice encrypted with the old take's key must be dropped: the new
    // take has no key yet, and decrypting it with the old one would emit noise.
    packets.add(
      _encryptedSlice(0, _plainFrame(0), fileKey: fileKey, nonce: nonce),
    );
    await _pump(150);
    expect(stream.state.bytesReceived, 0);
    expect(await _export(fileId).length(), 0);

    // A plaintext boundary header/slice is the only thing this keyless take
    // may accept.
    packets.add(_shortHead(fileId));
    await _pump(30);
    packets.add(_slice(0, 0x11));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the new keyless take accepts a plaintext slice',
    );
    await stream.stop();
    expect(await _export(fileId).length(), 160);
  }, timeout: const Timeout(Duration(seconds: 20)));

  // ── 14. device-key pause/continue keeps the same take ───────────────
  test(
    'a device-key pause/continue appends the same take instead of fresh',
    () async {
      final ble = _FakeBle()..probeRecording = false;
      // The production default (`loadPersistedState: true`) plus a real journal
      // is the shape the false positive missed: with the journal disabled the
      // decision fell through the `identity == null` branch and never exercised
      // the persisted `identityUnproven`/live-sink rules.
      final store = TakeIdentityStore(
        debugFile: File(
          p.join(_root.path, 'AnkerRecorder', 'take_identity.json'),
        ),
      );
      await store.load();
      addTearDown(store.close);
      final c = _controller(
        ble,
        takeIdentityStore: store,
        loadPersistedState: true,
      );
      addTearDown(c.dispose);
      final fileId = _newFileId();

      // Device key starts the take; the App never sent 0x18/82 01.
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'the device take is live',
      );
      ble.emitSlice(0, 0x11);
      ble.emitSlice(1, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 320,
        reason: 'the device take wrote two frames',
      );
      final token = c.realtimeState.takeToken;
      expect(token, isNotNull);
      expect(
        token! < 0,
        isTrue,
        reason: 'a device-key take carries a negative token',
      );
      // The journal really is on: the device take has a persisted identity
      // (fresh-but-unproven), so the continuation below must be decided by the
      // policy, not by the journal-off `identity == null` shortcut.
      expect(store.isLoaded, isTrue);
      expect(
        store.identityForToken(token)?.fileId,
        fileId,
        reason: 'the device take is journaled',
      );

      // The device pauses. A non-App status 2 is only a claim for 2 s, so wait
      // for the confirmation instead of treating the first frame as truth.
      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        timeout: const Duration(seconds: 5),
        reason: 'the device pause is confirmed',
      );
      expect(c.recording, isFalse);
      expect(
        store.identityForToken(token)?.phase,
        TakePhase.paused,
        reason: 'the confirmed device pause is journaled before the continue',
      );
      expect(store.identityForToken(token)?.liveObserved, isTrue,
          reason: 'the short pause keeps the journal live edge');
      expect(store.identityForToken(token)?.identityUnproven, isFalse);

      // The device continues the *same* take before the stream's own 2 s pause
      // settle finalizes it. Re-announcing the same file is the current
      // transport proof; it must resume, not quarantine.
      ble.emitRecordStatus(fileId);
      await _pump(100);
      ble.emitSlice(2, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 480,
        reason: 'the continued take appends its third frame',
      );
      expect(c.realtimeState.active, isTrue);
      expect(c.realtimeState.finalizeReason, isNull);
      expect(
        c.realtimeState.takeToken,
        token,
        reason: 'a continue never mints a second identity',
      );
      expect(
        store.identityForToken(token)?.phase,
        TakePhase.paused,
        reason: 'the resumed live edge may not move the journal back to live',
      );
      final quarantine = Directory(
        p.join(_root.path, 'AnkerRecorder', 'exports', '.quarantine'),
      );
      expect(
        quarantine.existsSync() ? quarantine.listSync() : const <FileSystemEntity>[],
        isEmpty,
        reason: 'the same take is appended, never quarantined',
      );
      await _pump(100);
      await _expectFileLength(_export(fileId), 480);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // ── 15. the same continue after the pause settle ─────────────────────
  test(
    'a device-key continue after a 2 s pause settle still appends for an '
    'App take',
    () async {
      final ble = _FakeBle()..probeRecording = false;
      final store = TakeIdentityStore(
        debugFile: File(p.join(_root.path, 'take_identity.json')),
      );
      await store.load();
      addTearDown(store.close);
      final c = _controller(ble, takeIdentityStore: store);
      addTearDown(c.dispose);
      final fileId = _newFileId();

      // App start, then the device streams the take.
      expect(await c.startRecord(), isTrue);
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'the App take is live',
      );
      ble.emitSlice(0, 0x11);
      ble.emitSlice(1, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 320,
        reason: 'the App take wrote two frames',
      );
      final token = c.realtimeState.takeToken;
      expect(token, isNotNull);
      expect(token!, greaterThan(0), reason: 'an App take has a positive token');

      // The *device key* pauses. The claim is confirmed after 2 s and the
      // stream's own 2 s settle removes the sink; this is the long-pause shape
      // that used to be indistinguishable from a new take.
      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        timeout: const Duration(seconds: 5),
        reason: 'the device pause is confirmed',
      );
      await _until(
        () => !c.realtimeState.active &&
            c.realtimeState.finalizeReason == 'recording_paused',
        timeout: const Duration(seconds: 6),
        reason: 'the pause settle finalized the sink',
      );
      await _waitForWavPartCleanup();
      final paused = store.identityForToken(token)!;
      expect(paused.phase, TakePhase.paused);
      expect(paused.liveObserved, isTrue,
          reason: 'an App take keeps its live edge across the pause');
      expect(paused.identityUnproven, isFalse);

      // The device continues the same file. The App's identity is paused and
      // the device reports this exact current file, so this must append.
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        timeout: const Duration(seconds: 8),
        reason: 'the continued take is live',
      );
      expect(c.realtimeState.resumedSession, isTrue);
      expect(c.realtimeState.bytesReceived, 320);
      expect(c.realtimeState.quarantinedPath, isNull);
      expect(c.realtimeState.takeToken, token);
      expect(c.realtimeState.identityUnproven, isFalse);
      expect(_quarantined(fileId), isEmpty);

      ble.emitSlice(2, 0x22);
      await _until(
        () => c.realtimeState.bytesReceived == 480,
        reason: 'the continued slice is appended',
      );
      await _expectFileLength(_export(fileId), 480);

      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'device confirmed stop');
      ble.emitFileDone();
      await _until(() => !c.realtimeState.active, reason: 'done final');
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // ── 16. a proven device take keeps appending after a long pause ──────
  test(
    'a device-key long pause then continue appends the proven same-file take',
    () async {
      final ble = _FakeBle()..probeRecording = false;
      final store = TakeIdentityStore(
        debugFile: File(p.join(_root.path, 'take_identity.json')),
      );
      await store.load();
      addTearDown(store.close);
      final c = _controller(ble, takeIdentityStore: store);
      addTearDown(c.dispose);
      final fileId = _newFileId();

      // Device key starts; no App token/_AppTake exists. The first live edge
      // proves this take's own fresh/live boundary (never App ownership).
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'the device take is live',
      );
      final token = c.realtimeState.takeToken;
      expect(token, isNotNull);
      expect(token!, lessThan(0), reason: 'device takes use the negative space');
      expect(
        c.realtimeState.identityUnproven,
        isFalse,
        reason: 'the live edge proves this take boundary, not App ownership',
      );
      expect(store.identityForToken(token)?.liveObserved, isTrue);
      expect(store.identityForToken(token)?.identityUnproven, isFalse);
      ble.emitSlice(0, 0x11);
      ble.emitSlice(1, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 320,
        reason: 'the device take wrote two frames',
      );

      // Long pause: 2 s claim confirmation + 2 s sink settle.
      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        timeout: const Duration(seconds: 5),
        reason: 'the device pause is confirmed',
      );
      await _until(
        () => !c.realtimeState.active &&
            c.realtimeState.finalizeReason == 'recording_paused',
        timeout: const Duration(seconds: 6),
        reason: 'the pause settle finalized the sink',
      );
      await _waitForWavPartCleanup();
      final paused = store.identityForToken(token)!;
      expect(paused.phase, TakePhase.paused);
      expect(paused.liveObserved, isTrue,
          reason: 'the long pause keeps the live edge');
      expect(paused.identityUnproven, isFalse);

      // The device continues the same file after the sink is gone. The journal
      // proved this take reached live and the 1A06 names this exact file, so
      // the old export is appended instead of quarantined.
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        timeout: const Duration(seconds: 8),
        reason: 'the continued take is live',
      );
      expect(c.realtimeState.resumedSession, isTrue);
      expect(c.realtimeState.bytesReceived, 320);
      expect(c.realtimeState.takeToken, token,
          reason: 'the continue never mints a second identity');
      expect(c.realtimeState.identityUnproven, isFalse);
      expect(c.realtimeState.quarantinedPath, isNull);
      expect(_quarantined(fileId), isEmpty);
      final after = store.identityForToken(token)!;
      expect(after.phase, TakePhase.paused);
      expect(after.liveObserved, isTrue);
      expect(after.identityUnproven, isFalse);

      // The continued take only appends its own bytes.
      ble.emitSlice(2, 0x22);
      await _until(
        () => c.realtimeState.bytesReceived == 480,
        reason: 'the continued slice is appended',
      );
      await _expectFileLength(_export(fileId), 480);

      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'device confirmed stop');
      ble.emitFileDone();
      await _until(() => !c.realtimeState.active, reason: 'done final');
      await _pump(150);
      expect(c.pendingDeviceDeleteCount, 0);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  // ── 17. A device take paused before its first live edge ───────────────
  test(
    'a device take paused before its first live edge quarantines a same-id '
    'export on a long-pause continue',
    () async {
      final ble = _FakeBle()..probeRecording = false;
      final store = TakeIdentityStore(
        debugFile: File(
          p.join(_root.path, 'AnkerRecorder', 'take_identity.json'),
        ),
      );
      await store.load();
      addTearDown(store.close);
      final c = _controller(
        ble,
        takeIdentityStore: store,
        loadPersistedState: true,
      );
      addTearDown(c.dispose);
      final fileId = _newFileId();

      // Hold the 1A/07 head write: the take is journaled as `starting`, but
      // the session never publishes `live` (the file-key/session latency
      // window).
      ble.blockStartFor(fileId);
      ble.emitRecordStatus(fileId);
      await _until(
        () => store.identityForFile(fileId)?.phase == TakePhase.starting,
        reason: 'the device take is journaled as starting',
      );
      final starting = store.identityForFile(fileId)!;
      final token = starting.token;
      expect(token, lessThan(0));
      expect(
        starting.liveObserved,
        isFalse,
        reason: 'the held 1A/07 never reached a live edge',
      );
      // Captured now, asserted after the append checks: the append is the
      // user-visible regression, so a pre-fix run must fail there first.
      final startingUnproven = starting.identityUnproven;
      expect(c.realtimeState.active, isFalse);

      // Pause before the first live edge: 2 s claim confirmation + 2 s sink
      // settle. The take never had an in-process live sink to prove itself.
      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        timeout: const Duration(seconds: 5),
        reason: 'the device pause is confirmed',
      );
      await _until(
        () => !c.realtimeState.active &&
            c.realtimeState.finalizeReason == 'recording_paused',
        timeout: const Duration(seconds: 6),
        reason: 'the pause settle dropped the sink',
      );
      final paused = store.identityForToken(token)!;
      expect(paused.phase, TakePhase.paused);
      expect(paused.fileId, fileId);
      expect(
        paused.liveObserved,
        isFalse,
        reason: 'a pause before the first live edge cannot claim a live edge',
      );
      final pausedUnproven = paused.identityUnproven;

      // An older export for the same id already exists. It cannot belong to
      // this take: the continue must quarantine it, never append it.
      final path = _export(fileId);
      await path.parent.create(recursive: true);
      await path.writeAsBytes(Uint8List.fromList(List<int>.filled(320, 0x33)));
      ble.releaseStartFor(fileId);
      await _pump(100);

      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        timeout: const Duration(seconds: 8),
        reason: 'the continued take is live',
      );
      expect(c.realtimeState.resumedSession, isFalse);
      expect(c.realtimeState.bytesReceived, 0);
      expect(c.realtimeState.identityUnproven, isTrue);
      expect(c.realtimeState.quarantinedPath, isNotNull);
      expect(await path.length(), 0, reason: 'the fresh export starts empty');
      final quarantined = _quarantined(fileId);
      expect(quarantined, hasLength(1));
      expect(await quarantined.single.length(), 320);
      expect(
        startingUnproven,
        isFalse,
        reason: 'the starting row proves its own fresh boundary; it is not App '
            'ownership proof',
      );
      expect(
        pausedUnproven,
        isTrue,
        reason: 'a device take paused before live proves nothing',
      );
      final after = store.identityForToken(token)!;
      expect(after.phase, TakePhase.paused);
      expect(
        after.liveObserved,
        isFalse,
        reason: 'the rejected fresh live edge may not set liveObserved',
      );
      expect(after.identityUnproven, isTrue);
      expect(after.canResume, isFalse);

      ble.emitSlice(0, 0x22);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: 'the fresh take accepts its own slice',
      );
      await _expectFileLength(path, 160);
      expect(await quarantined.single.length(), 320);

      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'device confirmed stop');
      ble.emitFileDone();
      await _until(() => !c.realtimeState.active, reason: 'done final');
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  // ── 18. An App take's short device-key pause ──────────────────────────
  test(
    'an App take appends across a device-key pause before the 2 s settle',
    () async {
      final ble = _FakeBle()..probeRecording = false;
      final store = TakeIdentityStore(
        debugFile: File(p.join(_root.path, 'take_identity.json')),
      );
      await store.load();
      addTearDown(store.close);
      final c = _controller(ble, takeIdentityStore: store);
      addTearDown(c.dispose);
      final fileId = _newFileId();

      // App start, then the device streams the take.
      expect(await c.startRecord(), isTrue);
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'the App take is live',
      );
      ble.emitSlice(0, 0x11);
      ble.emitSlice(1, 0x11);
      await _until(
        () => c.realtimeState.bytesReceived == 320,
        reason: 'the App take wrote two frames',
      );
      final token = c.realtimeState.takeToken;
      expect(token, isNotNull);
      expect(token!, greaterThan(0), reason: 'an App take has a positive token');

      // Device-key pause: the claim confirms after 2 s, but the stream's own
      // 2 s settle has not run yet, so the sink is still open.
      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        timeout: const Duration(seconds: 5),
        reason: 'the device pause is confirmed',
      );
      expect(c.realtimeState.active, isTrue,
          reason: 'the pause settle has not run yet');

      // Continue before the settle: the same live sink under the same token is
      // in-process proof, so this is an append, not a fresh open.
      ble.emitRecordStatus(fileId);
      await _pump(100);
      expect(c.realtimeState.active, isTrue);
      expect(c.realtimeState.finalizeReason, isNull);
      expect(c.realtimeState.takeToken, token);
      expect(c.realtimeState.bytesReceived, 320);
      expect(c.realtimeState.resumedSession, isFalse);
      final quarantine = Directory(
        p.join(_root.path, 'AnkerRecorder', 'exports', '.quarantine'),
      );
      expect(
        quarantine.existsSync()
            ? quarantine.listSync()
            : const <FileSystemEntity>[],
        isEmpty,
        reason: 'the same take is appended, never quarantined',
      );

      ble.emitSlice(2, 0x22);
      await _until(
        () => c.realtimeState.bytesReceived == 480,
        reason: 'the continued slice is appended',
      );
      await _expectFileLength(_export(fileId), 480);

      // The pause settle must have been disarmed: the take stays live past the
      // original 2 s window.
      await _pump(2200);
      expect(c.realtimeState.active, isTrue);
      expect(c.realtimeState.finalizeReason, isNull);

      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'device confirmed stop');
      ble.emitFileDone();
      await _until(() => !c.realtimeState.active, reason: 'done final');
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  // ── 14. stale short head vs. the takeover barrier ────────────────────
  test('a stale short head cannot clear a takeover barrier', () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final release = Completer<void>();
    var gateStarts = false;
    final y = _newFileId();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (gateStarts && _isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
          await release.future;
        }
      },
      crypto: DeviceCrypto(),
      // Long enough that the plaintext fallback cannot interfere.
      headBoundaryTimeout: const Duration(seconds: 5),
    );
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await stream.dispose();
      await packets.close();
    });

    await stream.startForFile(y);
    expect(stream.state.active, isTrue);
    expect(stream.state.bytesReceived, 0);

    // A transport status that names no file only advances the receive order;
    // the takeover start below records that order as its head boundary.
    packets.add(_transportStatus(0));
    await _pump(20);

    gateStarts = true;
    final headsBefore = writes
        .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId))
        .length;
    final token = stream.beginTransportTakeover();
    final starting = stream.startForFile(y, takeoverToken: token);
    await _until(
      () => writes
              .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId))
              .length >
          headsBefore,
      reason: 'the takeover 1A07 is on the wire (gated)',
    );

    // A short head received before that write is the previous take's tail. It
    // must not release the barrier that the new start just armed.
    packets.add(_shortHead(y).withRxSeq(1));
    await _pump(40);
    if (!release.isCompleted) release.complete();
    await starting;

    packets.add(_slice(0, 0x44));
    await _pump(80);
    expect(
      stream.state.bytesReceived,
      0,
      reason: 'a stale head cannot admit slices before the real boundary',
    );
    expect(
      stream.state.integritySuspect,
      isTrue,
      reason: 'a takeover session is never a complete take',
    );

    // A head received after the start really is this take's boundary.
    packets.add(_shortHead(y).withRxSeq(9));
    await _pump(20);
    packets.add(_slice(1, 0x55));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the post-start head admits the take slices',
    );
    await stream.stop();
  }, timeout: const Timeout(Duration(seconds: 20)));

  // ── 15. concurrent resume re-arm ─────────────────────────────────────
  test('a concurrent resume re-arm is rejected', () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    var gateResumes = false;
    final crypto = _sessionCrypto();
    final fileId = _newFileId();
    final fileKey = _bytes(0x77, 32);
    final nonce = _bytes(0x88, 16);
    final sessionNonce = _bytes(0x99, 16);
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (gateResumes &&
            _isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
          await gate.future;
        }
      },
      crypto: crypto,
    );
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await stream.dispose();
      await packets.close();
    });

    int headWrites() => writes
        .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId))
        .length;

    await stream.startForFile(fileId);
    packets.add(
      _fileHeadPacket(
        fileId: fileId,
        fileSize: 0,
        crypto: crypto,
        fileKey: fileKey,
        nonce: nonce,
        sessionNonce: sessionNonce,
      ),
    );
    await _pump(60);
    packets.add(
      _encryptedSlice(0, _plainFrame(0), fileKey: fileKey, nonce: nonce),
    );
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the keyed session is live and resumable',
    );
    expect(crypto.hasFileDecryptor('$fileId'), isTrue);

    gateResumes = true;
    final headsBefore = headWrites();

    // The device paused and resumes within the settle window: the controller
    // asks for a re-arm exactly once per resume edge.
    final first = stream.resumeCurrentFile();
    await _until(
      () => headWrites() > headsBefore,
      reason: 'the first re-arm is on the wire (gated)',
    );

    // A second edge while the first write is still in flight must be refused
    // instead of putting a second 1A/07 on the wire. The timeout only turns a
    // hang (the old concurrent write) into a clear failure.
    final second = await stream
        .resumeCurrentFile()
        .timeout(const Duration(seconds: 2), onTimeout: () => true);
    expect(
      second,
      isFalse,
      reason: 'a re-arm already in flight owns the transport',
    );

    gate.complete();
    expect(await first, isTrue);
    expect(
      headWrites(),
      headsBefore + 1,
      reason: 'exactly one resume 1A/07 reaches the wire',
    );
    expect(stream.state.active, isTrue);
    expect(stream.state.bytesReceived, 160);
    await stream.stop();
  }, timeout: const Timeout(Duration(seconds: 20)));
}

// ── controller helpers ───────────────────────────────────────────────────

RecorderController _controller(
  _FakeBle ble, {
  bool encryptReady = true,
  TakeIdentityStore? takeIdentityStore,
  bool loadPersistedState = false,
}) {
  return RecorderController(
      loadPersistedState: loadPersistedState,
      ble: ble,
      takeIdentityStore: takeIdentityStore,
      deviceStartProbeTimeout: const Duration(milliseconds: 500),
      deviceDeleteFlushDelay: const Duration(milliseconds: 20),
      deviceDeleteRetryDelays: const [Duration(milliseconds: 40)],
      deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
      fileListQuietWindow: const Duration(milliseconds: 20),
      fileListPageTimeout: const Duration(milliseconds: 300),
      fileListRunTimeout: const Duration(milliseconds: 600),
    )
    ..connected = true
    ..encryptReady = encryptReady
    ..phase = AppPhase.ready;
}

int _idCounter = 0;

/// A fileId well after "now" so the take-timestamp plausibility gate passes.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 5000 + _idCounter++;
}

/// Waits until the best-effort WAV conversion of a finalized take released its
/// `.wav.part`. In this offline suite the Opus decoder is unavailable, so the
/// conversion fails and removes the part; the fresh-open quarantine must not
/// observe it half-way through.
Future<void> _waitForWavPartCleanup() async {
  final dir = Directory(p.join(_root.path, 'AnkerRecorder', 'exports'));
  await _until(
    () =>
        !dir.existsSync() ||
        dir
            .listSync()
            .whereType<File>()
            .every((file) => !file.path.endsWith('.wav.part')),
    timeout: const Duration(seconds: 5),
    reason: 'the WAV conversion released its .wav.part',
  );
}

Future<void> _pump([int milliseconds = 0]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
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

/// Waits until [file] exists and holds exactly [expected] bytes, then asserts.
///
/// `IOSink.add` queues the slice asynchronously: the in-memory
/// `bytesReceived` counter advances before the bytes reach the file, so a
/// direct `length()` read after a counter wait races the file write under
/// disk contention.
Future<void> _expectFileLength(
  File file,
  int expected, {
  String? reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!(file.existsSync() && file.lengthSync() == expected)) {
    if (DateTime.now().isAfter(deadline)) {
      final actual = file.existsSync() ? '${file.lengthSync()} bytes' : 'missing';
      fail(
        '${reason ?? 'file length'}: expected $expected bytes in '
        '${p.basename(file.path)}, got $actual',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(await file.length(), expected, reason: reason);
}

// ── frame helpers ────────────────────────────────────────────────────────

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

/// fileId of a 1A/07 `startTransportAudioFile` command (u32 LE at offset 13).
int _frameFileId(List<int> frame) =>
    frame.length < 17 ? -1 : readU32Le(frame, 13);

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
}) {
  return DecodedPacket(
    raw: raw ?? Uint8List(0),
    statusByte: 1,
    cmdType: cmdType,
    cmdId: cmdId,
    payload: Uint8List.fromList(payload),
  );
}

/// One 1A/08 slice: 9-byte prefix + [seq u32][flags][160 B frame].
///
/// The first payload byte is the CELT TOC 0xbc, so the slice is written as
/// plaintext when no file key is known; the remaining bytes carry [fill].
DecodedPacket _slice(int seq, int fill) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  for (var i = 14; i < raw.length; i++) {
    raw[i] = i == 14 ? 0xbc : fill;
  }
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

/// A short (no-key) 1A/07 head: 17 raw bytes, file id at offset 9.
///
/// `AudioFileSecretKey.parseFrame` requires 97 bytes, so this is the plaintext
/// transport boundary; the stream uses it only to clear a takeover head
/// barrier.
DecodedPacket _shortHead(int fileId) {
  final raw = Uint8List(17);
  raw.setRange(9, 13, u32Le(fileId));
  return _packet(RxCmd.transportType, RxCmd.fileHeadId, raw: raw);
}

/// 1A/06 transport status carrying the next file id.
DecodedPacket _transportStatus(int fileId) =>
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId));

/// Deterministic test bytes: [seed] + [length] positions.
Uint8List _bytes(int seed, int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
);

/// A `DeviceCrypto` that already completed ECDH with a known session key.
DeviceCrypto _sessionCrypto() =>
    DeviceCrypto()..sessionKey = _bytes(0xA5, 32);

/// One 160-byte plaintext Opus frame for the keyed-stream tests.
///
/// The first byte is the CELT TOC 0xbc; the rest is deterministic so the
/// decrypted output can be compared byte for byte.
Uint8List _plainFrame(int seq) {
  final out = Uint8List(160);
  for (var i = 0; i < out.length; i++) {
    out[i] = (0xbc + i + seq * 17) & 0xFF;
  }
  out[0] = 0xbc;
  return out;
}

/// One `1A/08` slice carrying `plain` encrypted with the per-file AES-CTR
/// stream (the cipher is symmetric, so the same call encrypts and decrypts).
DecodedPacket _encryptedSlice(
  int seq,
  Uint8List plain, {
  required Uint8List fileKey,
  required Uint8List nonce,
}) {
  final cipher = AesCtrStreamDecrypt(
    fileKey: fileKey,
    nonce: nonce,
  ).decryptChunk(plain, seq);
  if (cipher == null) throw StateError('test AES-CTR encryption failed');
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, cipher);
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

/// A real encrypted `1A/07` file head.
///
/// 97 bytes on the wire: 9-byte header + file id (4) + file size (4) + nonce
/// (16) + wrapped file key (46) + session nonce (16) + error code (1) +
/// checksum. The file key is wrapped with AES-CTR under [crypto]'s ECDH
/// session key, exactly as the device does.
DecodedPacket _fileHeadPacket({
  required int fileId,
  required int fileSize,
  required DeviceCrypto crypto,
  required Uint8List fileKey,
  required Uint8List nonce,
  required Uint8List sessionNonce,
}) {
  final sessionKey = crypto.sessionKey;
  if (sessionKey == null || sessionKey.length != 32) {
    throw StateError('test crypto needs a 32-byte session key');
  }
  final material = Uint8List.fromList([
    ...utf8.encode(DeviceCrypto.fileKeyMagic),
    ...fileKey,
  ]);
  final wrapped = DeviceCrypto.aesCtrDecrypt(
    data: material,
    key: sessionKey,
    iv: sessionNonce,
  );
  if (wrapped == null) throw StateError('test file-key wrap failed');
  final payload = Uint8List(87);
  payload.setRange(0, 4, u32Le(fileId));
  payload.setRange(4, 8, u32Le(fileSize));
  payload.setRange(8, 24, nonce);
  payload.setRange(24, 70, wrapped);
  payload.setRange(70, 86, sessionNonce);
  payload[86] = 0;
  final total = 10 + payload.length; // header + payload + checksum = 97
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    RxCmd.transportType, RxCmd.fileHeadId,
    total & 0xFF, (total >> 8) & 0xFF,
    ...payload,
  ];
  final raw = Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
  return _packet(
    RxCmd.transportType,
    RxCmd.fileHeadId,
    payload: payload,
    raw: raw,
  );
}

// ── fake BLE ─────────────────────────────────────────────────────────────

/// Fake `BleService`: a controllable packet stream plus a write log.
///
/// It plays the two device answers the controller needs to make progress:
/// the `getDeviceInfo` start probe and the `0x2E/01` ECDH reply (real
/// secp256r1 math, so `completeHandshake` accepts it unless
/// [handshakeMismatch] is set). 1A/07 writes can be held open per file id to
/// model a start that is still in flight.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = <List<int>>[];

  final Map<int, Completer<void>> _startGates = <int, Completer<void>>{};

  /// Answer used by the `getDeviceInfo` start probe.
  bool probeRecording = false;

  /// Opt-in inventory reply for `1B/0E` `listFiles` requests.
  Map<int, int>? listResponse;

  /// When true the ECDH reply carries a shared key that cannot match, so
  /// `completeHandshake` fails.
  bool handshakeMismatch = false;

  int _rx = 0;
  bool _closed = false;

  @override
  int get rxSeq => _rx;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  bool get isConnecting => false;

  void blockStartFor(int fileId) {
    _startGates[fileId] = Completer<void>();
  }

  void releaseStartFor(int fileId) {
    final gate = _startGates.remove(fileId);
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
    if (_isCmd(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      emitDeviceInfo(recording: probeRecording);
      return;
    }
    if (_isCmd(frame, RxCmd.encryptType, RxCmd.encryptHandshakeId)) {
      _answerHandshake(frame);
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
      final gate = _startGates[_frameFileId(frame)];
      if (gate != null) await gate.future;
    }
    if (_isCmd(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      final response = listResponse;
      if (response != null) {
        Timer.run(() {
          if (_closed || _packets.isClosed) return;
          final data = ByteData(2 + response.length * 12 + 8);
          data.setUint16(0, response.length, Endian.little);
          var offset = 2;
          for (final entry in response.entries) {
            data.setUint32(offset, entry.key, Endian.little);
            offset += 4;
            data.setUint32(offset, entry.key + 1, Endian.little);
            offset += 4;
            data.setUint32(offset, entry.value, Endian.little);
            offset += 4;
          }
          _emitWithSeq(
            _packet(
              RxCmd.transportTypeAlt,
              RxCmd.fileListId,
              payload: data.buffer.asUint8List(),
            ),
          );
        });
      }
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  List<List<int>> startFramesFor(int fileId) => writes
      .where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == fileId,
      )
      .toList();

  int countCmd(int type, int id, List<int> payload) => writes
      .where((f) => _isCmd(f, type, id) && _hasPayload(f, payload))
      .length;

  static bool _hasPayload(List<int> frame, List<int> payload) {
    if (frame.length < 9 + payload.length + 1) return false;
    for (var i = 0; i < payload.length; i++) {
      if (frame[9 + i] != payload[i]) return false;
    }
    return true;
  }

  void emitRecordStatus(int fileId) => _emitWithSeq(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  /// `0x18/0x82` status: `0` stop (with an optional duration), `1` start,
  /// `2` pause.
  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emitWithSeq(
      _packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload),
    );
  }

  /// One plaintext 1A/08 slice. A slice carries no file id.
  void emitSlice(int seq, int fill) => _emitWithSeq(_slice(seq, fill));

  void emitFileDone() =>
      _emitWithSeq(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  /// A short (no-key) `1A/07` head for [fileId].
  ///
  /// 17 raw bytes with the file id at offset 9. It carries no key block, so
  /// [AudioFileSecretKey.parseFrame] returns null and the stream treats it as
  /// a plaintext transport boundary — exactly what a takeover-started session
  /// waits for before it accepts any slice.
  void emitShortHead(int fileId) =>
      _emitWithSeq(_shortHead(fileId));

  /// A 66-byte device_info frame; `raw[59]` is the recording bit.
  ///
  /// [rxSeq] pins the *receive* order, modelling a packet that was received
  /// before a later request but delivered afterwards.
  void emitDeviceInfo({required bool recording, int? rxSeq}) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    final packet = _packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw);
    if (rxSeq != null) {
      _emit(packet.withRxSeq(rxSeq));
    } else {
      _emitWithSeq(packet);
    }
  }

  void _emitWithSeq(DecodedPacket packet) => _emit(packet.withRxSeq(++_rx));

  void _emit(DecodedPacket packet) {
    if (!_closed && !_packets.isClosed) _packets.add(packet);
  }

  /// 0x2E/01 reply: device pubkey (65 B @9) + shared secret (32 B @74).
  void _answerHandshake(List<int> frame) {
    if (frame.length < 9 + 65) return;
    final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
    final device = DeviceCrypto();
    final devicePublicKey = device.ensureKeyPair();
    var shared = device.computeEcdhShared(appPublicKey) ?? Uint8List(32);
    if (handshakeMismatch) shared = Uint8List(32);
    final raw = Uint8List(106);
    raw.setRange(9, 74, devicePublicKey);
    raw.setRange(74, 106, shared);
    _emitWithSeq(
      _packet(
        RxCmd.encryptType,
        RxCmd.encryptHandshakeId,
        raw: raw,
        payload: shared,
      ),
    );
  }
}
