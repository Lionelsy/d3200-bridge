import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/app_test_root.dart';

/// One isolated root per test file: a shared `systemTemp/AnkerRecorder`
/// export left by a parallel suite would be treated as a paused/resumed take
/// (append offset > 0) and turn a fresh start into a resumption (D13).
late AppTestRoot _testRoot;

/// Builds an RX frame whose status byte reads success.
DecodedPacket _rx(int cmdType, int cmdId, List<int> payload) {
  final length = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    cmdType, cmdId, length & 0xFF, length >> 8,
    ...payload,
  ];
  return DecodedPacket.fromBytes([...body, ProtocolFrame.checksum(body)]);
}

File _export(int fileId) => File(_testRoot.exportPath(fileId));

/// `<exports>/.quarantine` — where a fresh take preserves a previous take that
/// used the same device file id.
Directory get _quarantineDir =>
    Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));

/// Files the stream moved for [fileId] (`<id>.quarantined-<token>-<micros>.*`).
/// The key sidecar written next to an encrypted quarantine is excluded.
List<File> _quarantinedFiles(int fileId) {
  final dir = _quarantineDir;
  if (!dir.existsSync()) return const [];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    return name.startsWith('$fileId.quarantined-') &&
        !name.endsWith('.key.json');
  }).toList();
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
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

/// One plaintext 160-B Opus slice (TOC 0xbc, so no file key is needed).
DecodedPacket _plaintextSlice(int seq, {int fill = 0x11}) {
  final payload = <int>[
    ...u32Le(seq),
    0, // flags
    0xbc,
    ...List<int>.filled(159, fill),
  ];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

/// One ciphertext-looking 160-B slice: its first byte is not the CELT TOC, so
/// a session without the file key must drop it instead of writing it.
DecodedPacket _opaqueSlice(int seq) {
  final payload = <int>[
    ...u32Le(seq),
    0, // flags
    0x00,
    ...List<int>.filled(159, 0x77),
  ];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

/// 1A06 transport status carrying the next file ID.
DecodedPacket _transportStatus(int fileId) =>
    _rx(RxCmd.transportType, RxCmd.recordStatusId, u32Le(fileId));

RealtimeBleStream _stream(StreamController<DecodedPacket> packets) =>
    RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_realtime_stream_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  // Quarantine targets and file key material outlive a stream; clear both so
  // a take opened by an earlier test cannot leak a recorded token or key into
  // the next one. Individual tests own their `<fileId>.opus` cleanup.
  setUp(() async {
    final quarantine = _quarantineDir;
    if (await quarantine.exists()) await quarantine.delete(recursive: true);
    final keys = _testRoot.fileKeysFile;
    if (await keys.exists()) await keys.delete();
  });

  test('a lone FF payload is a refusal even with a success status byte', () {
    // Captured from firmware 03.56: 09 FF 00 00 01 1B 0E 0B 00 FF 3C
    final refused = _rx(0x1B, 0x0E, const [0xFF]);
    expect(refused.raw.last, 0x3C);
    expect(refused.isRejected, isTrue);
    expect(refused.isSuccess, isFalse);

    final empty = _rx(0x0B, 0x87, const []);
    expect(empty.isRejected, isFalse);
    expect(empty.isSuccess, isTrue);

    final list = _rx(0x1B, 0x0E, const [0xFF, 0x00]);
    expect(list.isRejected, isFalse);
  });

  test('refused realtime request leaves no empty export', () async {
    const fileId = 1700000101;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await _export(fileId).exists()) await _export(fileId).delete();
    });

    await stream.startForFile(fileId);
    expect(await _export(fileId).exists(), isTrue);

    final settled = stream.stateStream.firstWhere((s) => !s.active);
    packets.add(_rx(RxCmd.transportType, RxCmd.fileHeadId, const [0xFF]));
    final state = await settled.timeout(const Duration(seconds: 5));

    expect(state.message, isNotEmpty);
    expect(state.finalizeReason, 'rejected');
    expect(state.sequenceGaps, 0);
    expect(state.resumedSession, isFalse);
    expect(await _export(fileId).exists(), isFalse);
  });

  test('stopping before any audio arrives leaves no empty export', () async {
    const fileId = 1700000102;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await _export(fileId).exists()) await _export(fileId).delete();
    });

    await stream.startForFile(fileId);
    expect(await stream.stop(), isNull);
    final state = stream.state;
    expect(state.active, isFalse);
    expect(state.finalizeReason, 'stop');
    expect(state.sequenceGaps, 0);
    expect(state.resumedSession, isFalse);
    expect(await _export(fileId).exists(), isFalse);

    // A path-less finalize (sink already closed) still reports why it ended.
    expect(await stream.stop(), isNull);
    expect(stream.state.path, isNull);
    expect(stream.state.finalizeReason, 'stop');
  });

  test('an idle 1A06 alone never starts a session or creates an export', () async {
    const fileId = 1700000110;
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
      },
      crypto: DeviceCrypto(),
    );
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    // The listener is attached from construction. A 1A06 only announces the
    // device's file; it must never open a sink or write a 1A/07 by itself.
    packets.add(_transportStatus(fileId));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(stream.state.active, isFalse);
    expect(stream.state.fileId, isNull);
    expect(stream.state.path, isNull);
    expect(writes, isEmpty, reason: 'a 1A06 must not write a 1A/07');
    expect(await file.exists(), isFalse);

    // The controller is the single start owner; an explicit start still works.
    await stream.startForFile(fileId);
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);
    final starts = writes.where(
      (f) =>
          f.length >= 7 &&
          f[5] == RxCmd.transportType &&
          f[6] == RxCmd.fileHeadId,
    );
    expect(starts, hasLength(1));
    expect(readU32Le(starts.single, 13), fileId);
  });

  test(
    'ciphertext slices without a key are dropped, plaintext passes',
    () async {
      const fileId = 1700000103;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      final file = _export(fileId);
      if (await file.exists()) await file.delete();
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);

      DecodedPacket slice(int firstByte) {
        final payload = <int>[
          0, 0, 0, 0, // sequence
          0, // flags
          firstByte,
          ...List<int>.filled(159, 0x11),
        ];
        return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
      }

      // No 1A07 head/key: a ciphertext-looking slice must not reach the file.
      packets.add(slice(0x00));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(await file.length(), 0);

      // An unencrypted stream starts every 160-B slice with the CELT TOC 0xbc.
      packets.add(slice(0xbc));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await stream.stop();
      expect(await file.length(), 160);
      expect((await file.readAsBytes()).first, 0xbc);
    },
  );

  test('copyWith keeps and clears the finalize facts', () {
    const live = RealtimeStreamState();
    expect(live.finalizeReason, isNull);
    expect(live.sequenceGaps, 0);
    expect(live.resumedSession, isFalse);

    final finalState = live.copyWith(
      active: true,
      fileId: 1700000110,
      path: '/tmp/a.opus',
      bytesReceived: 160,
      message: '实时接收 0.2 KB',
      finalizeReason: 'done',
      sequenceGaps: 2,
      resumedSession: true,
    );
    expect(finalState.active, isTrue);
    expect(finalState.fileId, 1700000110);
    expect(finalState.path, '/tmp/a.opus');
    expect(finalState.bytesReceived, 160);
    expect(finalState.finalizeReason, 'done');
    expect(finalState.sequenceGaps, 2);
    expect(finalState.resumedSession, isTrue);

    final restarted = finalState.copyWith(
      active: true,
      sequenceGaps: 0,
      resumedSession: false,
      clearFinalizeReason: true,
    );
    expect(restarted.finalizeReason, isNull);
    expect(restarted.sequenceGaps, 0);
    expect(restarted.resumedSession, isFalse);
    expect(restarted.fileId, 1700000110);
  });

  test(
    'file done reports the done reason with a contiguous sequence',
    () async {
      const fileId = 1700000111;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = _export(fileId);
      if (await file.exists()) await file.delete();
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);
      final settled = stream.stateStream.firstWhere((s) => !s.active);
      for (var seq = 0; seq < 3; seq++) {
        packets.add(_plaintextSlice(seq));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      packets.add(_rx(RxCmd.transportType, RxCmd.fileDoneId, const []));

      final state = await settled.timeout(const Duration(seconds: 5));
      expect(state.active, isFalse);
      expect(state.fileId, fileId);
      expect(state.finalizeReason, 'done');
      expect(state.sequenceGaps, 0);
      expect(state.resumedSession, isFalse);
      expect(state.bytesReceived, 480);
      expect(await file.length(), 480);
    },
  );

  test('a missing slice sequence number counts as one gap', () async {
    const fileId = 1700000112;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    for (final seq in [0, 1, 3]) {
      packets.add(_plaintextSlice(seq));
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await stream.stop();

    final state = stream.state;
    expect(state.active, isFalse);
    expect(state.finalizeReason, 'stop');
    expect(state.sequenceGaps, 1);
    expect(state.resumedSession, isFalse);
    expect(state.bytesReceived, 480);
    expect(await file.length(), 480);
  });

  test('a duplicated slice sequence number is dropped, not appended', () async {
    const fileId = 1700000113;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    for (final seq in [0, 1, 1, 2]) {
      packets.add(_plaintextSlice(seq));
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await stream.stop();

    final state = stream.state;
    expect(state.finalizeReason, 'stop');
    // A retransmitted slice is written once and does not break continuity.
    expect(state.sequenceGaps, 0);
    expect(state.resumedSession, isFalse);
    expect(state.bytesReceived, 480);
    expect(await file.length(), 480);
  });

  test('slice identity tracking stays bounded on a long take', () async {
    const fileId = 1700000120;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    // More than one window of unique seqs: the dedup map must evict the oldest
    // entries instead of growing for the whole take.
    for (var seq = 0; seq < RealtimeBleStream.seenSeqWindow + 200; seq++) {
      packets.add(_plaintextSlice(seq));
    }
    await Future<void>.delayed(const Duration(milliseconds: 600));

    expect(stream.seenSeqCount, RealtimeBleStream.seenSeqWindow);
    // A retransmit older than the window has no hash left to compare; it must
    // be dropped, not appended after the newest slice in the file.
    packets.add(_plaintextSlice(0));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await stream.stop();
    final state = stream.state;
    expect(state.sequenceGaps, 0);
    expect(await file.length(), (RealtimeBleStream.seenSeqWindow + 200) * 160);
  });

  test(
    'a conflicting duplicate slice is dropped and marks the take suspect',
    () async {
      const fileId = 1700000119;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = _export(fileId);
      if (await file.exists()) await file.delete();
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
        final incomplete = File('${file.path}.incomplete');
        if (await incomplete.exists()) await incomplete.delete();
      });

      await stream.startForFile(fileId);
      packets.add(_plaintextSlice(0));
      packets.add(_plaintextSlice(1));
      // Same seq, different bytes: the first copy is kept and the take can
      // never be published as complete, even though the byte count is exact.
      packets.add(_plaintextSlice(1, fill: 0x22));
      packets.add(_plaintextSlice(2));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await stream.stop();

      final state = stream.state;
      expect(state.finalizeReason, 'stop');
      expect(state.integritySuspect, isTrue);
      expect(state.bytesReceived, 480);
      expect(
        state.sequenceGaps,
        0,
        reason: 'the first copy keeps continuity; the conflict is flagged',
      );
      expect(
        await file.exists(),
        isFalse,
        reason: 'a conflicting duplicate never yields a complete .opus',
      );
      final bytes = await File('${file.path}.incomplete').readAsBytes();
      expect(bytes.length, 480);
      expect(
        bytes.sublist(160, 320).skip(1).every((v) => v == 0x11),
        isTrue,
        reason: 'the first copy is kept; the conflicting copy is not appended',
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test('appending to an existing export reports a resumed session', () async {
    const fileId = 1700000114;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(320, 0x11));
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    expect(stream.state.resumedSession, isTrue);
    expect(stream.state.bytesReceived, 320);
    expect(
      stream.state.takeToken,
      isNull,
      reason: 'a legacy/direct start carries no take identity',
    );
    expect(stream.takeTokenForFile(fileId), isNull);
    expect(
      _quarantinedFiles(fileId),
      isEmpty,
      reason: 'legacy append must keep the historical behavior',
    );

    packets.add(_plaintextSlice(0));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await stream.stop();

    final state = stream.state;
    expect(state.finalizeReason, 'stop');
    expect(state.resumedSession, isTrue);
    expect(state.sequenceGaps, 0);
    expect(state.bytesReceived, 480);
    expect(await file.length(), 480);
  });

  test(
    'a pause/resume keeps the retransmit window for the same file',
    () async {
      const fileId = 1700000121;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = _export(fileId);
      if (await file.exists()) await file.delete();
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);
      packets.add(_plaintextSlice(0));
      packets.add(_plaintextSlice(1));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final settled = stream.stateStream.firstWhere(
        (s) => !s.active && s.finalizeReason == 'recording_stopped',
      );
      stream.onRecordingStopped();
      await settled.timeout(const Duration(seconds: 5));

      // Reopening the same file after the pause finalize must not forget which
      // slices were already written: the device may retransmit seq 1.
      await stream.startForFile(fileId);
      expect(stream.state.resumedSession, isTrue);
      packets.add(_plaintextSlice(1));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await stream.stop();

      final state = stream.state;
      expect(state.sequenceGaps, 0);
      expect(await file.length(), 320);
    },
  );

  test('switching files keeps the old counters and resets them', () async {
    const firstId = 1700000115;
    const secondId = 1700000116;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final first = _export(firstId);
    final second = _export(secondId);
    for (final file in [first, second]) {
      if (await file.exists()) await file.delete();
    }
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      for (final file in [first, second]) {
        if (await file.exists()) await file.delete();
      }
    });

    await stream.startForFile(firstId);
    final switched = stream.stateStream.firstWhere(
      (s) => !s.active && s.fileId == firstId,
    );
    packets.add(_plaintextSlice(0));
    packets.add(_plaintextSlice(1));
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final nextActive = stream.stateStream.firstWhere(
      (s) => s.active && s.fileId == secondId,
    );
    // `1A/06` only announces the newer file; starts are owned by the
    // controller, so the test requests the switch explicitly.
    packets.add(_transportStatus(secondId));
    await stream.startForFile(secondId);

    final previous = await switched.timeout(const Duration(seconds: 5));
    expect(previous.finalizeReason, 'switch');
    expect(previous.sequenceGaps, 0);
    expect(previous.bytesReceived, 320);

    await nextActive.timeout(const Duration(seconds: 5));
    expect(stream.state.finalizeReason, isNull);

    // The new file restarts at seq 0; it must not be counted as a gap against
    // the previous file's last sequence number.
    packets.add(_plaintextSlice(0));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await stream.stop();

    final state = stream.state;
    expect(state.fileId, secondId);
    expect(state.finalizeReason, 'stop');
    expect(state.sequenceGaps, 0);
    expect(state.resumedSession, isFalse);
    expect(state.bytesReceived, 160);
  });

  test('a resume with no file key keeps the pause settle timer', () async {
    const fileId = 1700000117;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    expect(stream.state.active, isTrue);

    // No 1A07 head ever arrived, so there is no decryptor and nothing to
    // re-arm. `resumeCurrentFile()` must not consume the pause settle timer:
    // otherwise the session stays "active" forever with no slices, no timer and
    // no recovery through the 2 s finalize → listFiles → startForFile path.
    stream.onRecordingStopped();
    expect(await stream.resumeCurrentFile(), isFalse);

    final settled = stream.stateStream.firstWhere(
      (s) => !s.active && s.finalizeReason == 'recording_stopped',
    );
    final state = await settled.timeout(const Duration(seconds: 5));
    expect(state.active, isFalse);
    expect(state.finalizeReason, 'recording_stopped');
  });

  // ── A1 take identity: fresh never appends, resume appends only its take ──

  test('a fresh take quarantines the reused id instead of appending', () async {
    const fileId = 1700000201;
    const token = 900201;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(320, 0x11));
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );

    final opened = stream.state;
    expect(opened.active, isTrue);
    expect(opened.fileId, fileId);
    expect(opened.bytesReceived, 0);
    expect(opened.resumedSession, isFalse);
    expect(opened.takeToken, token);
    expect(stream.takeTokenForFile(fileId), token);
    expect(
      await file.length(),
      0,
      reason: 'a new take must open an empty canonical export',
    );

    final quarantinedPath = opened.quarantinedPath;
    expect(quarantinedPath, isNotNull);
    final quarantined = File(quarantinedPath!);
    expect(await quarantined.exists(), isTrue);
    expect(
      await quarantined.length(),
      320,
      reason: 'the previous take keeps every byte it wrote',
    );
    expect(p.basename(quarantined.path), contains('quarantined-$token-'));
    expect(p.basename(quarantined.path), endsWith('.opus'));
    expect(
      ExportCatalog.isSupportedExportPath(quarantined.path),
      isFalse,
      reason: 'the local library must never present a quarantined take',
    );

    packets.add(_plaintextSlice(0, fill: 0x22));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the new take to write its first slice',
    );
    await stream.stop();

    final state = stream.state;
    expect(state.active, isFalse);
    expect(state.finalizeReason, 'stop');
    expect(state.bytesReceived, 160);
    expect(state.resumedSession, isFalse);
    expect(state.takeToken, token);
    expect(
      state.quarantinedPath,
      quarantinedPath,
      reason: 'the final names the artifact its own open moved',
    );
    expect(await file.length(), 160);
    expect(
      await quarantined.length(),
      320,
      reason: 'the new take must never append to the old take',
    );
  });

  test('a fresh take quarantines same-id sidecars and the old file key', () async {
    const fileId = 1700000202;
    const token = 900202;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final exports = _testRoot.exportsDir;
    await exports.create(recursive: true);
    final canonical = _export(fileId);
    final wav = File(p.join(exports.path, '$fileId.wav'));
    final incomplete = File('${canonical.path}.incomplete');
    await canonical.writeAsBytes(List<int>.filled(160, 0x11));
    await wav.writeAsBytes(List<int>.filled(64, 0x22));
    await incomplete.writeAsBytes(List<int>.filled(32, 0x33));

    // A take that was already converted to WAV (or left half-written) is still
    // the old take; the fresh open must move it, never adopt it as the new
    // take's local copy.
    final keys = _testRoot.fileKeysFile;
    await keys.parent.create(recursive: true);
    final keyHex = List.filled(32, 'aa').join();
    final nonceHex = List.filled(12, 'bb').join();
    await keys.writeAsString(
      jsonEncode(<String, dynamic>{
        '$fileId': <String, dynamic>{
          'key': keyHex,
          'nonce': nonceHex,
          'savedAt': '2026-01-01T00:00:00.000Z',
        },
      }),
    );

    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      for (final path in [canonical.path, wav.path, incomplete.path]) {
        final f = File(path);
        if (await f.exists()) await f.delete();
      }
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );

    expect(
      await canonical.length(),
      0,
      reason: 'the canonical name belongs to the new, still empty take',
    );
    for (final path in [wav.path, incomplete.path]) {
      expect(
        await File(path).exists(),
        isFalse,
        reason: '$path still claims to be the current take',
      );
    }
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(3));
    final suffixes = quarantined.map((f) => p.basename(f.path)).toList();
    expect(suffixes.where((n) => n.endsWith('.opus')), hasLength(1));
    expect(suffixes.where((n) => n.endsWith('.wav')), hasLength(1));
    expect(suffixes.where((n) => n.endsWith('.opus.incomplete')), hasLength(1));

    final quarantinedOpus = quarantined.firstWhere(
      (f) => f.path.endsWith('.opus') && !f.path.endsWith('.incomplete'),
    );
    final keySidecar = File('${quarantinedOpus.path}.key.json');
    expect(
      await keySidecar.exists(),
      isTrue,
      reason: 'an encrypted old take is useless without its key material',
    );
    final preserved =
        jsonDecode(await keySidecar.readAsString()) as Map<String, dynamic>;
    expect(preserved['key'], keyHex);
    expect(preserved['nonce'], nonceHex);

    final store = jsonDecode(await keys.readAsString()) as Map<String, dynamic>;
    expect(
      store.containsKey('$fileId'),
      isFalse,
      reason: 'the new take has no identity for the old key',
    );
    expect(stream.crypto.hasFileDecryptor('$fileId'), isFalse);

    await stream.stop();
  });

  test('a WAV-only old take is quarantined before a fresh open', () async {
    const fileId = 1700000210;
    const token = 900210;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final exports = _testRoot.exportsDir;
    await exports.create(recursive: true);
    final canonical = _export(fileId);
    final wav = File(p.join(exports.path, '$fileId.wav'));
    await wav.writeAsBytes(List<int>.filled(64, 0x22));
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      for (final path in [canonical.path, wav.path]) {
        final f = File(path);
        if (await f.exists()) await f.delete();
      }
    });

    // The previous take was already converted to WAV, so only the sidecar
    // exists. It is still the old take: the fresh open must move it instead of
    // treating the new recording as a continuation of that audio.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );

    expect(await wav.exists(), isFalse);
    expect(await canonical.length(), 0);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(quarantined.single.path.endsWith('.wav'), isTrue);
    expect(await quarantined.single.length(), 64);

    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    await _until(
      () => canonical.existsSync() && canonical.lengthSync() == 160,
      reason: 'the fresh take writes its own frame',
    );
    expect(await quarantined.single.length(), 64);
    await stream.stop();
  });

  test('a resume with the same take token appends and keeps dedup', () async {
    const fileId = 1700000203;
    const token = 900203;
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async => writes.add(List<int>.from(frame)),
      crypto: DeviceCrypto(),
    );
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    packets.add(_plaintextSlice(0));
    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);

    final paused = stream.stateStream.firstWhere(
      (s) => !s.active && s.finalizeReason == 'recording_stopped',
    );
    stream.onRecordingStopped();
    final pausedState = await paused.timeout(const Duration(seconds: 5));
    expect(pausedState.resumedSession, isFalse);
    expect(pausedState.takeToken, token);
    expect(await file.length(), 320);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isTrue);
    expect(stream.state.bytesReceived, 320);
    expect(stream.state.takeToken, token);
    expect(
      stream.state.quarantinedPath,
      isNull,
      reason: 'the same take continues its canonical file',
    );
    expect(_quarantinedFiles(fileId), isEmpty);
    expect(writes, isNotEmpty);
    expect(
      readU32Le(writes.last, 9),
      320,
      reason: 'the resume asks the device to continue at the local offset',
    );
    expect(readU32Le(writes.last, 13), fileId);

    // The device may resend a slice written before the pause; the retained
    // window drops it instead of appending a duplicate.
    packets.add(_plaintextSlice(1));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(stream.state.bytesReceived, 320);
    expect(await file.length(), 320);

    packets.add(_plaintextSlice(2));
    await _until(() => stream.state.bytesReceived == 480);
    await stream.stop();

    final state = stream.state;
    expect(state.finalizeReason, 'stop');
    expect(state.sequenceGaps, 0);
    expect(state.resumedSession, isTrue);
    expect(state.takeToken, token);
    expect(await file.length(), 480);
  });

  test('a resume whose token does not match the file starts fresh', () async {
    const fileId = 1700000204;
    const token = 900204;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(320, 0x11));
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    // The stream never recorded a token for this id (the file predates this
    // process/take), so the resume cannot prove continuity and must fail
    // closed instead of appending another take's bytes.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );

    final opened = stream.state;
    expect(opened.resumedSession, isFalse);
    expect(opened.bytesReceived, 0);
    expect(opened.takeToken, token);
    expect(opened.quarantinedPath, isNotNull);
    expect(await file.length(), 0);
    expect(await File(opened.quarantinedPath!).length(), 320);
    expect(stream.takeTokenForFile(fileId), token);

    packets.add(_plaintextSlice(0, fill: 0x44));
    await _until(() => stream.state.bytesReceived == 160);
    await stream.stop();
    expect(await file.length(), 160);
  });

  test('a live take is superseded without publishing its path', () async {
    const fileId = 1700000205;
    const firstToken = 900205;
    const secondToken = 900206;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: firstToken,
    );
    packets.add(_plaintextSlice(0));
    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);

    final superseded = stream.stateStream.firstWhere(
      (s) =>
          s.finalizeReason == RealtimeStreamState.takeSupersededFinalizeReason,
    );
    // The new take starts while the old one is still live (no stop in
    // between): the old sink is finalized path-less, then quarantined.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: secondToken,
    );

    final oldFinal = await superseded.timeout(const Duration(seconds: 5));
    expect(oldFinal.active, isFalse);
    expect(
      oldFinal.path,
      isNull,
      reason: 'a superseded take must never be registered as the new result',
    );
    expect(oldFinal.bytesReceived, 320);
    expect(oldFinal.takeToken, firstToken);
    expect(
      oldFinal.quarantinedPath,
      isNull,
      reason: 'the quarantine runs after the supersede finalize',
    );

    final opened = stream.state;
    expect(opened.active, isTrue);
    expect(opened.fileId, fileId);
    expect(opened.takeToken, secondToken);
    expect(opened.bytesReceived, 0);
    expect(opened.resumedSession, isFalse);
    expect(opened.quarantinedPath, isNotNull);
    expect(await file.length(), 0);
    expect(
      await File(opened.quarantinedPath!).length(),
      320,
      reason: 'the superseded take keeps its bytes in quarantine',
    );

    packets.add(_plaintextSlice(0, fill: 0x55));
    await _until(() => stream.state.bytesReceived == 160);
    await stream.stop();
    expect(stream.state.finalizeReason, 'stop');
    expect(stream.state.takeToken, secondToken);
    expect(await file.length(), 160);
  });

  test('a fresh take never decrypts with the previous take key', () async {
    const fileId = 1700000207;
    const token = 900207;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(160, 0x11));
    final keys = _testRoot.fileKeysFile;
    await keys.parent.create(recursive: true);
    await keys.writeAsString(
      jsonEncode(<String, dynamic>{
        '$fileId': <String, dynamic>{
          'key': List.filled(32, 'cc').join(),
          'nonce': List.filled(12, 'dd').join(),
          'savedAt': '2026-01-01T00:00:00.000Z',
        },
      }),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    expect(stream.crypto.hasFileDecryptor('$fileId'), isFalse);

    // A ciphertext-looking slice must not reach the new file: the old key was
    // moved with the quarantined take, not inherited by this one.
    packets.add(_opaqueSlice(0));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(stream.state.bytesReceived, 0);
    expect(await file.length(), 0);

    packets.add(_plaintextSlice(0, fill: 0x66));
    await _until(() => stream.state.bytesReceived == 160);
    await stream.stop();
    expect(await file.length(), 160);
  });

  test('a stale tail in the fresh-reuse window is not replayed', () async {
    const fileId = 1700000220;
    const oldToken = 900220;
    const newToken = 900221;
    final packets = StreamController<DecodedPacket>.broadcast();
    final release = Completer<void>();
    final writes = <List<int>>[];
    var headWrites = 0;
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (frame.length >= 7 &&
            frame[5] == RxCmd.transportType &&
            frame[6] == RxCmd.fileHeadId) {
          headWrites++;
          // Hold only the *second* start (the fresh reuse). The old take must
          // open normally.
          if (headWrites >= 2) await release.future;
        }
      },
      crypto: DeviceCrypto(),
    );
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    // Take A owns the id in this process.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: oldToken,
    );
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    await stream.stop();
    expect(await file.length(), 160);

    // Take B reuses the id. There is no post-start 1A06: the controller starts
    // it from the current-transport list, so a slice arriving in this window
    // looks exactly like the old transport's tail.
    final startB = stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: newToken,
    );
    await _until(
      () => headWrites == 2,
      reason: "the fresh take's 1A07 is on the wire but held",
    );
    packets.add(_plaintextSlice(0, fill: 0x22));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    // The stream's published state still describes the previous take until the
    // held start completes; the file is the direct proof that the tail was not
    // buffered for replay.
    expect(
      await file.length(),
      0,
      reason: 'no stale byte may land in the new take',
    );

    release.complete();
    await startB;
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);
    expect(stream.state.takeToken, newToken);
    expect(
      stream.state.bytesReceived,
      0,
      reason: 'the dropped tail is not replayed by the completed start',
    );
    expect(stream.state.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 160);

    packets.add(_plaintextSlice(0, fill: 0x33));
    await _until(() => stream.state.bytesReceived == 160);
    await stream.stop();

    final bytes = await file.readAsBytes();
    expect(bytes.length, 160);
    expect(bytes.first, 0xbc);
    expect(
      bytes.skip(1).every((value) => value == 0x33),
      isTrue,
      reason: "only the new take's own slice is in its export",
    );
  });

  test('a fresh take forgets the previous take retransmit window', () async {
    const fileId = 1700000208;
    const firstToken = 900208;
    const secondToken = 900209;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: firstToken,
    );
    packets.add(_plaintextSlice(0));
    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);
    await stream.stop();

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: secondToken,
    );
    // Byte-identical to the old take's seq 0. If the fresh open kept the old
    // hash window this slice would be dropped as a retransmit and the new
    // take would silently lose its first 20 ms.
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    await stream.stop();

    final state = stream.state;
    expect(state.sequenceGaps, 0);
    expect(state.resumedSession, isFalse);
    expect(state.takeToken, secondToken);
    expect(await file.length(), 160);
  });

  test(
    'a device pause settle finalizes as paused, not a generic stop',
    () async {
      const fileId = 1700000122;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = _export(fileId);
      if (await file.exists()) await file.delete();
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);
      packets.add(_plaintextSlice(0));
      await _until(() => stream.state.bytesReceived == 160);

      // The controller calls this for a confirmed `0x18/82` status 2. The
      // finalize reason is what keeps the take's journal `paused`: a generic
      // `recording_stopped` would be treated as a terminal boundary for
      // device/background tokens.
      final settled = stream.stateStream.firstWhere(
        (s) => !s.active && s.finalizeReason == 'recording_paused',
      );
      stream.onRecordingStopped(paused: true);
      final finalState = await settled.timeout(const Duration(seconds: 5));
      expect(finalState.fileId, fileId);
      expect(finalState.bytesReceived, 160);
      expect(finalState.finalizeReason, 'recording_paused');
      expect(await file.length(), 160);
    },
  );
}
