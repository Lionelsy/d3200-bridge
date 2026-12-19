// Sink open/write/flush/close failures in the realtime export path.
//
// `IOSink.add` never throws: a failed async open (missing directory, unwritable
// file) or a disk-full write only surfaces on `IOSink.done` or when finalize
// flushes/closes the sink. The contract under test:
//
//  * a write-failed take is NEVER published as a saved export (no path, no
//    WAV conversion) — it lands in the suspect final (`实时文件不完整`);
//  * the take is left untrusted on disk: only the `.opus.incomplete`
//    diagnostic name survives, never the canonical `.opus`;
//  * `bytesReceived` (the in-memory counter) may run ahead of the disk; the
//    final keeps the counter as a diagnostic while the artifact holds the
//    bytes actually written;
//  * a write-failed final publishes no path and carries
//    `integritySuspect=true`, so the controller has no delete-candidate input
//    (policy drops suspect/length-mismatched evidence outright);
//  * normal writes still publish `实时文件已保存`, and the failure must not
//    taint the next session, pause/resume, empty cleanup or takeover.
//
// Injections are file-level and deterministic:
//  * a `chmod 0444` export file fails the append open with EACCES;
//  * a symlink pointing into a missing directory fails it with ENOENT.
// Both errors arrive asynchronously on `sink.done` after the session went
// live, exactly like a real disk-full write.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;

int _fileIdCounter = 0;
int _newFileId() => 1800000000 + (_fileIdCounter += 7);

Future<void> _chmod(String mode, String path) async {
  final result = await Process.run('chmod', [mode, path]);
  if (result.exitCode != 0) {
    throw StateError('chmod $mode $path failed: ${result.stderr}');
  }
}

/// Bounded wait on a stream condition. Never a sleep: the predicate is the
/// expectation, the deadline only bounds how long the stream may take.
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

/// `stop()` must complete even when the sink failed. If the finalize hangs on
/// the failed sink the test fails here, with the mechanism, instead of
/// tripping the suite-wide timeout.
Future<void> _boundedStop(RealtimeBleStream stream, String what) async {
  try {
    await stream.stop().timeout(const Duration(seconds: 5));
  } on TimeoutException {
    fail(
      '$what never completed: finalize is deadlocked on the failed sink. '
      'IOSink.flush() of a sink whose open/write errored never completes '
      '(dart:io io_sink.dart _StreamSinkImpl.flush awaits _controllerCompleter, '
      'which is never completed on the error path), so _finalizeOnce parks at '
      '`await sink?.flush()` forever and never publishes any final state.',
    );
  }
}

/// dispose() rides the same hung finalize; keep the teardown bounded so a
/// failing test reports its own failure instead of hanging the file.
Future<void> _boundedDispose(
  RealtimeBleStream stream,
  StreamController<DecodedPacket> packets,
) async {
  try {
    await stream.dispose().timeout(const Duration(seconds: 2));
  } on TimeoutException {
    // Reported by the test body already.
  }
  await packets.close();
}

DecodedPacket _rx(int cmdType, int cmdId, List<int> payload) {
  final length = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    cmdType, cmdId, length & 0xFF, length >> 8,
    ...payload,
  ];
  return DecodedPacket.fromBytes([...body, ProtocolFrame.checksum(body)]);
}

/// One plaintext 160-B Opus slice (TOC 0xbc, no file key needed).
DecodedPacket _plaintextSlice(int seq, {int fill = 0x11}) {
  final payload = <int>[
    ...u32Le(seq),
    0, // flags
    0xbc,
    ...List<int>.filled(159, fill),
  ];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

/// A short (no-key) 1A/07 head: 17 raw bytes, file id at offset 9. It is the
/// transport boundary a takeover-started session waits for.
DecodedPacket _shortHead(int fileId) {
  final raw = Uint8List(17);
  raw.setRange(9, 13, u32Le(fileId));
  return DecodedPacket(
    raw: raw,
    statusByte: 1,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.fileHeadId,
    payload: Uint8List.fromList(u32Le(fileId)),
  );
}

RealtimeBleStream _stream(StreamController<DecodedPacket> packets) =>
    RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_realtime_write_failure_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    final quarantine = Directory(
      p.join(_testRoot.exportsDir.path, '.quarantine'),
    );
    if (await quarantine.exists()) await quarantine.delete(recursive: true);
  });

  // ── ① a failed sink never publishes a saved take ──────────────────────

  test(
    'a failed sink open with written bytes is never published as saved',
    () async {
      final fileId = _newFileId();
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = File(_testRoot.exportPath(fileId));
      await _testRoot.exportsDir.create(recursive: true);
      // 320 bytes an earlier (resumed) take left on disk. The append open is
      // denied, so neither the old nor the new bytes may ever be published.
      await file.writeAsBytes(List<int>.filled(320, 0x11));
      await _chmod('444', file.path);
      addTearDown(() async {
        await _boundedDispose(stream, packets);
        if (await file.exists()) await _chmod('644', file.path);
        for (final candidate in [file, File('${file.path}.incomplete')]) {
          if (await candidate.exists()) await candidate.delete();
        }
      });

      await stream.startForFile(fileId);
      expect(stream.state.active, isTrue);

      packets.add(_plaintextSlice(0));
      packets.add(_plaintextSlice(1, fill: 0x22));
      await _until(
        () => stream.state.bytesReceived == 640,
        reason: 'the counter tracks accepted slices even while the sink fails',
      );
      // The inconsistency the final must react to: the counter is ahead of the
      // disk because every write died inside the failed sink.
      expect(
        file.lengthSync(),
        320,
        reason: 'the failed sink wrote nothing to disk',
      );

      await _boundedStop(stream, 'stop() after a failed sink with bytes');
      final state = stream.state;
      expect(state.active, isFalse);
      expect(state.finalizeReason, 'stop');
      expect(
        state.integritySuspect,
        isTrue,
        reason: 'a write-failed take is untrusted',
      );
      expect(
        state.path,
        isNull,
        reason: 'no published path: no registration, no WAV conversion and '
            'no delete-candidate input may come from a write-failed take',
      );
      expect(state.message, '实时文件不完整');
      expect(
        state.bytesReceived,
        640,
        reason: 'the counter stays as a diagnostic (it may exceed the disk)',
      );
      expect(
        file.existsSync(),
        isFalse,
        reason: 'a suspect take never keeps the canonical .opus name',
      );
      final incomplete = File('${file.path}.incomplete');
      expect(await incomplete.exists(), isTrue);
      expect(
        await incomplete.length(),
        320,
        reason: 'the diagnostic holds the bytes actually on disk, not the '
            'inflated counter',
      );
      final bytes = await incomplete.readAsBytes();
      expect(bytes.every((b) => b == 0x11), isTrue);
      expect(
        await File('${file.path}.wav').exists(),
        isFalse,
        reason: 'a suspect take is never converted',
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'a missing export directory (openWrite ENOENT) keeps the take incomplete',
    () async {
      final fileId = _newFileId();
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final path = _testRoot.exportPath(fileId);
      await _testRoot.exportsDir.create(recursive: true);
      // The append target lives inside a directory that does not exist, so
      // the open fails with ENOENT exactly like the design's injection.
      await Link(path).create(
        p.join(_testRoot.exportsDir.path, 'no-such-dir', 'target.opus'),
      );
      addTearDown(() async {
        await _boundedDispose(stream, packets);
        for (final candidate in [path, '$path.incomplete']) {
          final type = FileSystemEntity.typeSync(
            candidate,
            followLinks: false,
          );
          if (type == FileSystemEntityType.notFound) continue;
          if (type == FileSystemEntityType.link) {
            await Link(candidate).delete();
          } else {
            await File(candidate).delete();
          }
        }
      });

      await stream.startForFile(fileId);
      packets.add(_plaintextSlice(0, fill: 0x33));
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: 'the slice is counted although the sink cannot open',
      );
      expect(
        File(path).existsSync(),
        isFalse,
        reason: 'nothing can exist under the broken path',
      );

      await _boundedStop(stream, 'stop() after an ENOENT open');
      final state = stream.state;
      expect(state.finalizeReason, 'stop');
      expect(state.integritySuspect, isTrue);
      expect(
        state.path,
        isNull,
        reason: 'an unopenable export is never published as saved',
      );
      expect(state.message, '实时文件不完整');
      expect(state.bytesReceived, 160);
      expect(
        FileSystemEntity.typeSync(path, followLinks: false),
        FileSystemEntityType.notFound,
        reason: 'the broken name must not survive the finalize',
      );
      expect(
        FileSystemEntity.typeSync('$path.incomplete', followLinks: false),
        isNot(FileSystemEntityType.notFound),
        reason: 'the diagnostic name exists so the incomplete state is visible',
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'a failed sink open with no audio cleans the empty export and logs',
    () async {
      final fileId = _newFileId();
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets);
      final file = File(_testRoot.exportPath(fileId));
      await _testRoot.exportsDir.create(recursive: true);
      await file.writeAsBytes(const <int>[]);
      await _chmod('444', file.path);
      final logs = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() async {
        debugPrint = originalDebugPrint;
        await _boundedDispose(stream, packets);
        if (await file.exists()) await _chmod('644', file.path);
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);
      await _boundedStop(stream, 'stop() after a failed empty-sink open');

      final state = stream.state;
      expect(state.active, isFalse);
      expect(
        state.path,
        isNull,
        reason: 'an empty failed session publishes nothing',
      );
      expect(
        await file.exists(),
        isFalse,
        reason: 'empty cleanup still runs for a failed sink: no 0-byte export',
      );
      expect(
        logs.any((line) => line.contains('sink error')),
        isTrue,
        reason: 'the sink failure must be logged',
      );
      expect(
        logs.any((line) => line.contains('finalize flush/close failed')),
        isTrue,
        reason: 'the finalize close failure must be logged',
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  // ── ①/② normal writes and no cross-session taint ──────────────────────

  test('normal writes still publish the saved path with matching bytes',
      () async {
    final fileId = _newFileId();
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = File(_testRoot.exportPath(fileId));
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await _boundedDispose(stream, packets);
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    packets.add(_plaintextSlice(0));
    packets.add(_plaintextSlice(1));
    await _until(
      () => stream.state.bytesReceived == 320,
      reason: 'two slices accepted',
    );
    await _boundedStop(stream, 'stop() of a healthy session');

    final state = stream.state;
    expect(state.finalizeReason, 'stop');
    expect(
      state.path,
      file.path,
      reason: 'a healthy take keeps its published path',
    );
    expect(state.message, '实时文件已保存');
    expect(state.integritySuspect, isFalse);
    expect(
      state.bytesReceived,
      320,
      reason: 'counter and disk agree for a healthy take',
    );
    expect(await file.length(), 320);
  });

  test('a failed sink session does not taint the next take on the stream',
      () async {
    final failedId = _newFileId();
    final healthyId = _newFileId();
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final failedFile = File(_testRoot.exportPath(failedId));
    final healthyFile = File(_testRoot.exportPath(healthyId));
    await _testRoot.exportsDir.create(recursive: true);
    await failedFile.writeAsBytes(const <int>[]);
    await _chmod('444', failedFile.path);
    addTearDown(() async {
      await _boundedDispose(stream, packets);
      if (await failedFile.exists()) await _chmod('644', failedFile.path);
      for (final file in [failedFile, healthyFile]) {
        if (await file.exists()) await file.delete();
      }
      final incomplete = File('${failedFile.path}.incomplete');
      if (await incomplete.exists()) await incomplete.delete();
    });

    // Session A fails at open and (with no audio) finalizes path-less.
    await stream.startForFile(failedId);
    await _boundedStop(stream, 'stop() of the failed session');
    expect(
      stream.state.integritySuspect,
      isFalse,
      reason: 'an empty final carries no integrity flag (no bytes to doubt)',
    );

    // Session B on the same stream must behave exactly like a fresh stream.
    await stream.startForFile(healthyId);
    packets.add(_plaintextSlice(0));
    packets.add(_plaintextSlice(1, fill: 0x55));
    await _until(
      () => stream.state.bytesReceived == 320,
      reason: 'session B accepts its own slices',
    );
    await _boundedStop(stream, 'stop() of the healthy session');

    final state = stream.state;
    expect(
      state.path,
      healthyFile.path,
      reason: 'the healthy take is saved normally',
    );
    expect(state.message, '实时文件已保存');
    expect(
      state.integritySuspect,
      isFalse,
      reason: "the previous session's sink failure must not leak into the "
          'next one',
    );
    expect(await healthyFile.length(), 320);
  });

  // ── ② pause/resume, empty cleanup and takeover stay intact ────────────

  test('pause and resume still finalize as saved after the changes', () async {
    final fileId = _newFileId();
    const token = 910001;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = File(_testRoot.exportPath(fileId));
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await _boundedDispose(stream, packets);
      if (await file.exists()) await file.delete();
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);

    final paused = stream.stateStream.firstWhere(
      (s) => !s.active && s.finalizeReason == 'recording_paused',
    );
    stream.onRecordingStopped(paused: true);
    final pausedState = await paused.timeout(const Duration(seconds: 6));
    expect(pausedState.bytesReceived, 160);
    expect(pausedState.takeToken, token);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isTrue);
    expect(stream.state.bytesReceived, 160);

    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);
    await _boundedStop(stream, 'stop() after the resume');

    final state = stream.state;
    expect(state.finalizeReason, 'stop');
    expect(state.resumedSession, isTrue);
    expect(state.integritySuspect, isFalse);
    expect(state.path, file.path);
    expect(state.message, '实时文件已保存');
    expect(await file.length(), 320);
  });

  test('a takeover session still finalizes suspect without a published path',
      () async {
    final fileId = _newFileId();
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = File(_testRoot.exportPath(fileId));
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await _boundedDispose(stream, packets);
      if (await file.exists()) await file.delete();
      final incomplete = File('${file.path}.incomplete');
      if (await incomplete.exists()) await incomplete.delete();
    });

    final token = stream.beginTransportTakeover();
    await stream.startForFile(fileId, takeoverToken: token);
    expect(stream.state.active, isTrue);
    expect(
      stream.state.integritySuspect,
      isTrue,
      reason: 'a takeover-started session is never a complete take',
    );

    // The short head is the transport boundary; the slice after it proves the
    // barrier cleared (if it had not, the slice would be dropped and this
    // wait would fail instead of asserting a cleared flag we cannot read).
    packets.add(_shortHead(fileId));
    packets.add(_plaintextSlice(0, fill: 0x44));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the short head cleared the barrier so the slice is written',
    );

    await _boundedStop(stream, 'stop() of the takeover session');
    final state = stream.state;
    expect(state.finalizeReason, 'stop');
    expect(state.integritySuspect, isTrue);
    expect(state.path, isNull);
    expect(state.message, '实时文件不完整');
    expect(await file.exists(), isFalse);
    final bytes = await File('${file.path}.incomplete').readAsBytes();
    expect(bytes.length, 160);
    expect(bytes.first, 0xbc);
    expect(bytes.skip(1).every((v) => v == 0x44), isTrue);
  });

  test('a session that never receives audio still cleans its empty export',
      () async {
    final fileId = _newFileId();
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets);
    final file = File(_testRoot.exportPath(fileId));
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await _boundedDispose(stream, packets);
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    expect(await file.exists(), isTrue);
    await _boundedStop(stream, 'stop() of an empty healthy session');

    expect(stream.state.active, isFalse);
    expect(stream.state.path, isNull);
    expect(
      await file.exists(),
      isFalse,
      reason: 'a 0-byte export must not survive as a recording',
    );
  });
}
