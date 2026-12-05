// R9 gate: the Wi-Fi export must never save ciphertext or a truncated stream
// under a `.opus` name, and must not report it as an export success.
//
// Everything here is offline and deterministic: a loopback `HttpServer`
// performs the SDK-compatible WebSocket upgrade on an ephemeral port, then
// replays synthetic 1A/07 head + 1A/08 slices + 1A/0A done frames. No device,
// fixed port, SoftAP, or real recording is involved.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/app_test_root.dart';

/// Explicit per-file root: Wi-Fi exports must never land in a shared
/// `systemTemp/AnkerRecorder/exports` (D13).
late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_wifi_integrity_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() {
    // flutter_test installs a mock HttpClient that answers every request with
    // HTTP 400. This test talks to its own loopback WebSocket, so restore the
    // real client for the duration of the test.
    HttpOverrides.global = null;
  });

  test('exact short-head plaintext is saved byte-for-byte', () async {
    final fileId = 1700000201;
    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    final saved = await service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
      useSsl: false,
    );
    expect(saved, hasLength(1), reason: 'an exact 160 B file is complete');
    final bytes = await File(saved.single).readAsBytes();
    expect(bytes.length, 160);
    expect(bytes[0], 0xbc, reason: 'plaintext Opus TOC survives the export');
    expect(saved.single, endsWith('$fileId.opus'));
    addTearDown(() => _deleteIfExists(saved.single));
  });

  // (seq) A byte-identical retransmit is a link duplicate: it must be counted
  // once, not treated as a second frame or as a conflicting duplicate.
  test('a same-content retransmit is counted once and still completes',
      () async {
    final fileId = 1700000208;
    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 332)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0, fill: 0x11)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0, fill: 0x11)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(1, fill: 0x11)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    final saved = await service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: fileId, sizeBytes: 40)],
      useSsl: false,
    );
    expect(saved, hasLength(1));
    final bytes = await File(saved.single).readAsBytes();
    expect(
      bytes.length,
      320,
      reason: 'the retransmit must not inflate the 2-frame file',
    );
    expect(bytes[0], 0xbc);
    expect(bytes.sublist(0, 160).skip(1).every((v) => v == 0x11), isTrue);
    expect(bytes.sublist(160, 320).skip(1).every((v) => v == 0x11), isTrue);
    expect(File('${saved.single}.part').existsSync(), isFalse);
    addTearDown(() => _deleteIfExists(saved.single));
  });

  // A 105 min file has ~315k frames. Keeping every frame hash used to retain
  // ~28 MB; the transfer only needs a recent retransmit window because
  // sequence acceptance is strictly contiguous.
  test('a long file keeps only a bounded retransmit window', () async {
    final fileId = 1700000210;
    const totalFrames = 5000;
    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, totalFrames * 166)),
      for (var seq = 0; seq < totalFrames; seq++)
        _rxFrame(0x1A, 0x08, _plainSlicePayload(seq)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);
    var maxRetained = 0;
    final progress = service.progress.listen((_) {
      if (service.retainedFrameHashes > maxRetained) {
        maxRetained = service.retainedFrameHashes;
      }
    });
    addTearDown(progress.cancel);

    final saved = await service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: fileId, sizeBytes: totalFrames * 20)],
      useSsl: false,
    );
    expect(saved, hasLength(1));
    expect(maxRetained, greaterThan(1000), reason: 'the window filled');
    expect(
      maxRetained,
      lessThanOrEqualTo(4096),
      reason: 'old hashes are evicted instead of accumulating for the file',
    );
    final savedFile = File(saved.single);
    expect(await savedFile.length(), totalFrames * 160);
    addTearDown(() => _deleteIfExists(saved.single));
  });

  // A gap is rejected before an equal total byte count can make the export
  // look complete; this is the effective guard behind the final seq checklist.
  test('an equal-looking byte count with a sequence gap cannot complete',
      () async {
    final fileId = 1700000209;
    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 492)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0, fill: 0x11)),
      // seq 2 skips seq 1: three 160-B slices would total 480 B.
      _rxFrame(0x1A, 0x08, _plainSlicePayload(2, fill: 0x11)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(3, fill: 0x11)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 60)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('序号不连续'),
        ),
      ),
    );
    expect(File(await _exportPath(fileId)).existsSync(), isFalse);
    expect(File('${await _exportPath(fileId)}.part').existsSync(), isFalse);
  });

  test('a keyed head with no decryptor fails and leaves no .opus', () async {
    final fileId = 1700000202;
    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _keyedHeadPayload(fileId, 166)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('无法解密'),
        ),
      ),
    );
    expect(
      File(await _exportPath(fileId)).existsSync(),
      isFalse,
      reason: 'ciphertext must never be left behind as .opus',
    );
  });

  test('slices without a head fail closed and leave no .opus', () async {
    final fileId = 1700000203;
    final frames = <Uint8List>[
      // No 1A/07 head at all: the mode is unknowable.
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('未收到文件头'),
        ),
      ),
    );
    expect(File(await _exportPath(fileId)).existsSync(), isFalse);
  });

  test('a done signal on a truncated stream is not an export', () async {
    final fileId = 1700000204;
    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 332)),
      // Manifest expects two frames (320 B); only one arrives before done.
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 40)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('未接收完整文件'),
        ),
      ),
    );
    expect(
      File(await _exportPath(fileId)).existsSync(),
      isFalse,
      reason: 'a partial stream must be deleted, not saved as .opus',
    );
  });

  // (B) The head is a lower bound just like the manifest: a head larger than
  // the manifest must raise the completion requirement, and a later smaller
  // head must not shrink it again.
  test('a head larger than the manifest cannot be satisfied by its bytes',
      () async {
    final fileId = 1700000205;
    final frames = <Uint8List>[
      // Manifest says one frame (160 B), the head says two (320 B); a second,
      // smaller head must not shrink the requirement back to 160 B.
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 332)),
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    final path = await _exportPath(fileId);
    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('160/320'), contains('未接收完整文件')),
        ),
      ),
    );
    expect(File(path).existsSync(), isFalse, reason: 'no truncated .opus');
    expect(File('$path.part').existsSync(), isFalse, reason: 'no stale .part');
  });

  // (C) A failed retry must only remove its own .part; a previous complete
  // export must stay byte-identical.
  test('a failed retry preserves an existing complete .opus', () async {
    final fileId = 1700000206;
    final path = await _exportPath(fileId);
    final existingBytes = List<int>.generate(123, (i) => (i * 7) & 0xFF);
    await File(path).parent.create(recursive: true);
    await File(path).writeAsBytes(existingBytes);
    addTearDown(() async {
      try {
        await File(path).delete();
      } catch (_) {}
    });

    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 332)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(isA<StateError>()),
    );
    expect(
      await File(path).readAsBytes(),
      existingBytes,
      reason: 'the previous complete export is never opened or truncated',
    );
    expect(File('$path.part').existsSync(), isFalse);
  });

  // (seq) Same sequence with different content cannot be resolved locally:
  // fail closed instead of silently keeping/replacing audio.
  test('a duplicate sequence with different content fails closed', () async {
    final fileId = 1700000207;
    final frames = <Uint8List>[
      _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0, fill: 0x11)),
      _rxFrame(0x1A, 0x08, _plainSlicePayload(0, fill: 0x22)),
      _rxFrame(0x1A, 0x0A, const []),
    ];
    final device = await _FakeDevice.start(frames);
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    final path = await _exportPath(fileId);
    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('不一致'),
        ),
      ),
    );
    expect(File(path).existsSync(), isFalse, reason: 'conflicting audio fails');
    expect(File('$path.part').existsSync(), isFalse);
  });
}

// ── synthetic device ──────────────────────────────────────────────────────

class _FakeDevice {
  _FakeDevice(this._server) : endpoint = _endpointFor(_server);

  final HttpServer _server;
  final WifiEndpoint endpoint;

  static Future<_FakeDevice> start(List<Uint8List> frames) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(request);
      var sent = false;
      ws.listen((message) {
        if (sent || message is! String) return;
        sent = true;
        for (final frame in frames) {
          ws.add(frame);
        }
      });
    });
    return _FakeDevice(server);
  }

  static WifiEndpoint _endpointFor(HttpServer server) => WifiEndpoint(
    ssid: 'test',
    password: 'test',
    ip: '127.0.0.1',
    port: server.port,
  );

  Future<void> close() => _server.close(force: true);
}

// ── frame builders ────────────────────────────────────────────────────────

/// RX framing: `09 FF 00 00 | status | type | id | len u16 | payload | csum`.
Uint8List _rxFrame(int cmdType, int cmdId, List<int> payload) {
  final totalLength = 10 + payload.length;
  final bytes = <int>[
    0x09,
    0xFF,
    0x00,
    0x00,
    0x01,
    cmdType,
    cmdId,
    totalLength & 0xFF,
    (totalLength >> 8) & 0xFF,
    ...payload,
  ];
  var sum = 0;
  for (final b in bytes) {
    sum = (sum + (b & 0xFF)) & 0xFF;
  }
  bytes.add(sum);
  return Uint8List.fromList(bytes);
}

/// 17 B head: fileId @0, size @4 (both relative to the payload).
Uint8List _shortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  return payload;
}

/// 97 B head: a key block is present, so the stream must be ciphertext.
Uint8List _keyedHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(97);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  payload.fillRange(8, 97, 0x5a);
  payload[86] = 0; // raw offset 95 = errorCode
  return payload;
}

/// One 160 B plaintext Opus frame in the 166 B transport unit:
/// seq(4) + flags(1) + data(160) + pad(1), data starts with the 0xbc TOC.
Uint8List _plainSlicePayload(int seq, {int? fill}) {
  final payload = Uint8List(166);
  _writeU32(payload, 0, seq);
  payload[4] = 0;
  payload[5] = 0xbc;
  payload.fillRange(6, 166, fill ?? seq + 1);
  return payload;
}

void _writeU32(Uint8List target, int offset, int value) {
  target[offset] = value & 0xFF;
  target[offset + 1] = (value >> 8) & 0xFF;
  target[offset + 2] = (value >> 16) & 0xFF;
  target[offset + 3] = (value >> 24) & 0xFF;
}

Future<String> _exportPath(int fileId) async => _testRoot.exportPath(fileId);

Future<void> _deleteIfExists(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } catch (_) {}
}
