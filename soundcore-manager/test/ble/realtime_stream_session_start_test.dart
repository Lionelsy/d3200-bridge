// Session-start decisions of `RealtimeBleStream` reported to the controller.
//
// `onSessionOpened` is the single signal a new recording (fresh) starts versus
// a continuation of the same session (continuation). These cases pin:
//   * the full fresh/resume/legacy decision table of `_openSession`;
//   * that a kept open sink (compatible resume or legacy start),
//     `resumeCurrentFile()` and an open aborted before any sink exists report
//     no session open;
//   * that a fresh start over a live sink supersedes it and reports fresh;
//   * that the callback runs once per successful sink open, before the start
//     frame write completes and before the first decrypted frame, with the
//     take token already recorded for `takeTokenForFile`.
//
// All frames are synthetic and live under an isolated temp root; the keyed
// row uses the real `DeviceCrypto` with a deterministic session key. No
// device, network or Keychain is involved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;

const int _frameBytes = 160;

File _export(int fileId) => File(_testRoot.exportPath(fileId));

Directory get _quarantineDir =>
    Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));

/// Files the stream moved for [fileId] into `exports/.quarantine`.
List<File> _quarantinedFor(int fileId) {
  final dir = _quarantineDir;
  if (!dir.existsSync()) return const [];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    return name.startsWith('$fileId.quarantined-') &&
        !name.endsWith('.key.json');
  }).toList();
}

/// Deletes every export, quarantine entry and incomplete directory belonging
/// to [fileId] under the isolated root.
Future<void> _cleanupArtifacts(int fileId) async {
  Future<void> sweep(Directory dir) async {
    if (!await dir.exists()) return;
    await for (final entity in dir.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name.startsWith('$fileId')) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  await sweep(_testRoot.exportsDir);
  await sweep(_quarantineDir);
}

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

// -- synthetic protocol data ------------------------------------------------

Uint8List _bytes(int seed, int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
);

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: Uint8List.fromList(payload),
);

/// One `1A/08` slice carrying a 160-byte plaintext frame starting at 0xbc.
DecodedPacket _plainSlice(int seq, {int fill = 0x11}) {
  final raw = Uint8List(9 + 4 + 1 + _frameBytes);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0; // flags
  raw[14] = 0xbc;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

/// 1A06 transport status carrying the next file ID.
DecodedPacket _transportStatus(int fileId) =>
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId));

/// One deterministic 160-byte plaintext Opus frame for the keyed session.
Uint8List _plainFrame(int seq) {
  final out = Uint8List(_frameBytes);
  for (var i = 0; i < out.length; i++) {
    out[i] = (0xbc + i + seq * 17) & 0xFF;
  }
  out[0] = 0xbc;
  return out;
}

/// One `1A/08` slice carrying [plain] encrypted with the per-file AES-CTR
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
  final raw = Uint8List(9 + 4 + 1 + _frameBytes);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 14 + _frameBytes, cipher);
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

/// A real encrypted `1A/07` file head (97 bytes on the wire) whose file key
/// is wrapped under [crypto]'s ECDH session key.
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
  final total = 10 + payload.length;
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

DeviceCrypto _sessionCrypto() => DeviceCrypto()..sessionKey = _bytes(0xA5, 32);

bool _isStartFrame(List<int> frame) =>
    frame.length >= 7 &&
    frame[5] == RxCmd.transportType &&
    frame[6] == RxCmd.fileHeadId;

int _frameFileId(List<int> frame) =>
    frame.length < 17 ? -1 : readU32Le(frame, 13);

/// Builds a stream that records every session-open callback into [starts]
/// and registers teardown for the stream, packets and [ownedFileIds].
RealtimeBleStream _make(
  StreamController<DecodedPacket> packets, {
  required List<RealtimeSessionStart> starts,
  List<String>? events,
  DeviceCrypto? crypto,
  Future<void> Function(List<int> frame)? write,
  void Function(Uint8List frame)? onDecryptedFrame,
  List<int> ownedFileIds = const <int>[],
}) {
  final stream = RealtimeBleStream(
    packets: packets.stream,
    write: write ?? (_) async {},
    crypto: crypto ?? DeviceCrypto(),
    onSessionOpened: (start) {
      starts.add(start);
      events?.add('open:${start.name}');
    },
    onDecryptedFrame: (frame) {
      events?.add('frame');
      onDecryptedFrame?.call(frame);
    },
  );
  addTearDown(() async {
    await stream.dispose();
    await packets.close();
    for (final id in ownedFileIds) {
      await _cleanupArtifacts(id);
    }
  });
  return stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_session_start_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    final quarantine = _quarantineDir;
    if (await quarantine.exists()) await quarantine.delete(recursive: true);
    final keys = _testRoot.fileKeysFile;
    if (await keys.exists()) await keys.delete();
  });

  test('a fresh start reports a fresh session', () async {
    const fileId = 1710010101;
    const token = 101;
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final stream = _make(packets, starts: starts, ownedFileIds: const [fileId]);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );

    expect(starts, [RealtimeSessionStart.fresh]);
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);
    expect(stream.state.path, _testRoot.exportPath(fileId));
    expect(stream.state.resumedSession, isFalse);
    expect(stream.state.bytesReceived, 0);
    expect(stream.state.takeToken, token);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), token);
    expect(_export(fileId).existsSync(), isTrue);
    await stream.stop();
  });

  test('a resume with the matching take token and existing bytes reports a continuation', () async {
    const fileId = 1710010102;
    const token = 202;
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final stream = _make(packets, starts: starts, ownedFileIds: const [fileId]);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    expect(starts, [RealtimeSessionStart.fresh]);
    packets.add(_plainSlice(0));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the first take writes one plaintext slice',
    );
    await stream.stop();
    expect(stream.state.active, isFalse);

    starts.clear();
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );

    expect(starts, [RealtimeSessionStart.continuation]);
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isTrue);
    expect(stream.state.bytesReceived, _frameBytes);
    expect(stream.takeTokenForFile(fileId), token);
    await stream.stop();
  });

  test(
    'a resume with a matching null take token reports a continuation',
    () async {
      const fileId = 1710010103;
      final packets = StreamController<DecodedPacket>.broadcast();
      final starts = <RealtimeSessionStart>[];
      final stream = _make(
        packets,
        starts: starts,
        ownedFileIds: const [fileId],
      );

      await stream.startForFile(fileId);
      expect(starts, [RealtimeSessionStart.fresh]);
      packets.add(_plainSlice(0));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the legacy first take writes one plaintext slice',
      );
      await stream.stop();
      expect(stream.hasTakeTokenForFile(fileId), isTrue);
      expect(stream.takeTokenForFile(fileId), isNull);

      starts.clear();
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: null,
      );

      expect(starts, [RealtimeSessionStart.continuation]);
      expect(stream.state.active, isTrue);
      expect(stream.state.resumedSession, isTrue);
      expect(stream.state.bytesReceived, _frameBytes);
      expect(stream.takeTokenForFile(fileId), isNull);
      await stream.stop();
    },
  );

  test(
    'a resume with a mismatched take token reports a fresh session',
    () async {
      const fileId = 1710010104;
      final packets = StreamController<DecodedPacket>.broadcast();
      final starts = <RealtimeSessionStart>[];
      final stream = _make(
        packets,
        starts: starts,
        ownedFileIds: const [fileId],
      );

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 303,
      );
      expect(starts, [RealtimeSessionStart.fresh]);
      packets.add(_plainSlice(0));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the first take writes one plaintext slice',
      );
      await stream.stop();
      expect(_quarantinedFor(fileId), isEmpty);

      starts.clear();
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: 304,
      );

      expect(starts, [RealtimeSessionStart.fresh]);
      expect(stream.state.active, isTrue);
      expect(stream.state.resumedSession, isFalse);
      expect(stream.state.bytesReceived, 0);
      expect(stream.takeTokenForFile(fileId), 304);
      expect(
        _quarantinedFor(fileId),
        isNotEmpty,
        reason: 'the previous take is preserved in quarantine, not appended',
      );
      await stream.stop();
    },
  );

  test(
    'a resume of a file this stream never opened reports a fresh session',
    () async {
      const fileId = 1710010105;
      final existing = _export(fileId);
      await existing.parent.create(recursive: true);
      await existing.writeAsBytes(List<int>.filled(2 * _frameBytes, 0x44));
      final packets = StreamController<DecodedPacket>.broadcast();
      final starts = <RealtimeSessionStart>[];
      final stream = _make(
        packets,
        starts: starts,
        ownedFileIds: const [fileId],
      );

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: 404,
      );

      expect(starts, [RealtimeSessionStart.fresh]);
      expect(stream.state.active, isTrue);
      expect(stream.state.resumedSession, isFalse);
      expect(stream.state.bytesReceived, 0);
      expect(stream.takeTokenForFile(fileId), 404);
      expect(_quarantinedFor(fileId), isNotEmpty);
      expect(existing.existsSync(), isTrue);
      expect(existing.lengthSync(), 0);
      await stream.stop();
    },
  );

  test('a resume of a missing file reports a fresh session', () async {
    const fileId = 1710010106;
    const token = 505;
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final stream = _make(packets, starts: starts, ownedFileIds: const [fileId]);
    expect(_export(fileId).existsSync(), isFalse);
    stream.seedTakeTokenForFile(fileId, token);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );

    expect(starts, [RealtimeSessionStart.fresh]);
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isFalse);
    expect(stream.state.bytesReceived, 0);
    expect(stream.takeTokenForFile(fileId), token);
    await stream.stop();
  });

  test('a resume of an empty existing file reports a fresh session', () async {
    const fileId = 1710010107;
    const token = 506;
    final existing = _export(fileId);
    await existing.parent.create(recursive: true);
    await existing.writeAsBytes(const <int>[]);
    expect(existing.lengthSync(), 0);
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final stream = _make(packets, starts: starts, ownedFileIds: const [fileId]);
    stream.seedTakeTokenForFile(fileId, token);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );

    expect(starts, [RealtimeSessionStart.fresh]);
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isFalse);
    expect(stream.state.bytesReceived, 0);
    await stream.stop();
  });

  test(
    'a legacy start over an existing export reports a continuation',
    () async {
      const fileId = 1710010108;
      final packets = StreamController<DecodedPacket>.broadcast();
      final starts = <RealtimeSessionStart>[];
      final stream = _make(
        packets,
        starts: starts,
        ownedFileIds: const [fileId],
      );

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 105,
      );
      expect(starts, [RealtimeSessionStart.fresh]);
      packets.add(_plainSlice(0));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the first take writes one plaintext slice',
      );
      await stream.stop();

      starts.clear();
      await stream.startForFile(fileId);

      expect(starts, [RealtimeSessionStart.continuation]);
      expect(stream.state.active, isTrue);
      expect(stream.state.resumedSession, isTrue);
      expect(stream.state.bytesReceived, _frameBytes);
      await stream.stop();
    },
  );

  test('a legacy start of a new file reports a fresh session', () async {
    const fileId = 1710010109;
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final stream = _make(packets, starts: starts, ownedFileIds: const [fileId]);

    await stream.startForFile(fileId);

    expect(starts, [RealtimeSessionStart.fresh]);
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isFalse);
    expect(stream.state.bytesReceived, 0);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), isNull);
    await stream.stop();
  });

  test(
    'a legacy start over an empty existing file reports a fresh session',
    () async {
      const fileId = 1710010110;
      final existing = _export(fileId);
      await existing.parent.create(recursive: true);
      await existing.writeAsBytes(const <int>[]);
      final packets = StreamController<DecodedPacket>.broadcast();
      final starts = <RealtimeSessionStart>[];
      final stream = _make(
        packets,
        starts: starts,
        ownedFileIds: const [fileId],
      );

      await stream.startForFile(fileId);

      expect(starts, [RealtimeSessionStart.fresh]);
      expect(stream.state.active, isTrue);
      expect(stream.state.resumedSession, isFalse);
      expect(stream.state.bytesReceived, 0);
      await stream.stop();
    },
  );

  test('a resume with a non frame aligned offset reports a continuation and stays suspect', () async {
    const fileId = 1710010111;
    const token = 707;
    final existing = _export(fileId);
    await existing.parent.create(recursive: true);
    await existing.writeAsBytes(List<int>.filled(100, 0x11));
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final stream = _make(packets, starts: starts, ownedFileIds: const [fileId]);
    stream.seedTakeTokenForFile(fileId, token);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );

    expect(starts, [RealtimeSessionStart.continuation]);
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isTrue);
    expect(stream.state.bytesReceived, 100);
    expect(stream.state.integritySuspect, isTrue);
    await stream.stop();
  });

  test(
    'a compatible second start for the live sink reports no session open',
    () async {
      const fileId = 1710010112;
      const token = 808;
      final packets = StreamController<DecodedPacket>.broadcast();
      final starts = <RealtimeSessionStart>[];
      final writes = <List<int>>[];
      final stream = _make(
        packets,
        starts: starts,
        write: (frame) async {
          writes.add(List<int>.from(frame));
        },
        ownedFileIds: const [fileId],
      );

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: token,
      );
      expect(starts, [RealtimeSessionStart.fresh]);
      expect(writes.where(_isStartFrame).length, 1);

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: token,
      );
      await stream.startForFile(fileId);

      expect(starts, [
        RealtimeSessionStart.fresh,
      ], reason: 'the open sink keeps its session; no second open is reported');
      expect(
        writes.where(_isStartFrame).length,
        1,
        reason: 'no second start frame is written for a kept sink',
      );
      expect(stream.state.active, isTrue);
      expect(stream.state.fileId, fileId);
      expect(stream.state.bytesReceived, 0);
      await stream.stop();
    },
  );

  test('a fresh start over the live sink supersedes it and reports a fresh session', () async {
    const fileId = 1710010113;
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final stream = _make(packets, starts: starts, ownedFileIds: const [fileId]);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: 909,
    );
    expect(starts, [RealtimeSessionStart.fresh]);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: 910,
    );

    expect(starts, [RealtimeSessionStart.fresh, RealtimeSessionStart.fresh]);
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isFalse);
    expect(stream.state.takeToken, 910);
    expect(stream.takeTokenForFile(fileId), 910);
    await stream.stop();
  });

  test(
    'resumeCurrentFile on a keyed live session reports no session open',
    () async {
      const fileId = 1710010114;
      const token = 1009;
      final fileKey = _bytes(0x77, 32);
      final nonce = _bytes(0x88, 16);
      final sessionNonce = _bytes(0x99, 16);
      final crypto = _sessionCrypto();
      final packets = StreamController<DecodedPacket>.broadcast();
      final starts = <RealtimeSessionStart>[];
      final writes = <List<int>>[];
      final frames = <int>[];
      final stream = _make(
        packets,
        starts: starts,
        crypto: crypto,
        write: (frame) async {
          writes.add(List<int>.from(frame));
        },
        onDecryptedFrame: (frame) => frames.add(frame[0]),
        ownedFileIds: const [fileId],
      );

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: token,
      );
      expect(starts, [RealtimeSessionStart.fresh]);
      expect(writes.where(_isStartFrame).length, 1);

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
      await _until(
        () => crypto.hasFileDecryptor('$fileId'),
        reason: 'the keyed head initializes the file decryptor',
      );
      packets.add(
        _encryptedSlice(0, _plainFrame(0), fileKey: fileKey, nonce: nonce),
      );
      await _until(
        () => stream.state.bytesReceived == _frameBytes && frames.length == 1,
        reason: 'the keyed live session wrote one decrypted frame',
      );
      expect(frames, [0xbc]);

      final rearmed = await stream.resumeCurrentFile();

      expect(rearmed, isTrue);
      expect(starts, [
        RealtimeSessionStart.fresh,
      ], reason: 'the in-place re-arm opens no new session');
      expect(
        writes.where(_isStartFrame).length,
        2,
        reason: 'the re-arm writes its own start frame',
      );
      expect(stream.state.active, isTrue);
      expect(stream.state.fileId, fileId);
      expect(stream.state.bytesReceived, _frameBytes);
      await stream.stop();
    },
  );

  test('an open aborted by stop reports no session open and a later start reports fresh', () async {
    const fileId = 1710010115;
    final packets = StreamController<DecodedPacket>.broadcast();
    final starts = <RealtimeSessionStart>[];
    final writes = <List<int>>[];
    final stream = _make(
      packets,
      starts: starts,
      write: (frame) async {
        writes.add(List<int>.from(frame));
      },
      ownedFileIds: const [fileId],
    );

    final aborted = stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: 1002,
    );
    await stream.stop();
    await aborted;

    expect(starts, isEmpty, reason: 'the aborted open never completed a sink');
    expect(writes.where(_isStartFrame), isEmpty);
    expect(stream.state.active, isFalse);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: 1002,
    );

    expect(starts, [RealtimeSessionStart.fresh]);
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);
    await stream.stop();
  });

  test('the session opened callback runs before the start write and before the first decrypted frame', () async {
    const fileId = 1710010116;
    const token = 1001;
    final packets = StreamController<DecodedPacket>.broadcast();
    final events = <String>[];
    final frames = <int>[];
    final writes = <List<int>>[];
    final gate = Completer<void>();
    int? tokenAtOpen;
    var hasTokenAtOpen = false;
    late RealtimeBleStream stream;
    stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isStartFrame(frame) && _frameFileId(frame) == fileId) {
          await gate.future;
        }
      },
      crypto: DeviceCrypto(),
      headBoundaryTimeout: const Duration(seconds: 30),
      onSessionOpened: (start) {
        events.add('open:${start.name}');
        tokenAtOpen = stream.takeTokenForFile(fileId);
        hasTokenAtOpen = stream.hasTakeTokenForFile(fileId);
      },
      onDecryptedFrame: (frame) {
        events.add('frame');
        frames.add(frame[0]);
      },
    );
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileId);
    });

    final start = stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    await _until(
      () => writes.any(
        (frame) => _isStartFrame(frame) && _frameFileId(frame) == fileId,
      ),
      reason: 'the fresh start frame is on the wire (gated)',
    );

    // The callback already ran inside the open, before the start frame
    // write was allowed to complete, and the take token was recorded.
    expect(events, ['open:fresh']);
    expect(tokenAtOpen, token);
    expect(hasTokenAtOpen, isTrue);
    expect(stream.takeTokenForFile(fileId), token);
    expect(frames, isEmpty);

    // A slice arriving while the start write is gated is buffered and never
    // reaches the decoder before transport ownership.
    packets.add(_transportStatus(fileId));
    packets.add(_plainSlice(0));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the pending slice is admitted while the start write is gated',
    );
    expect(stream.state.active, isFalse);
    expect(events, [
      'open:fresh',
    ], reason: 'no frame reaches the decoder before transport ownership');
    expect(frames, isEmpty);

    if (!gate.isCompleted) gate.complete();
    await start;
    await _until(
      () => frames.length == 1,
      reason: 'the pending slice is replayed after the gate',
    );

    expect(events, ['open:fresh', 'frame']);
    expect(frames, [0xbc]);
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);
    await stream.stop();
  });
}
