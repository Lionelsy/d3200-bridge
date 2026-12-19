// Encrypted export protocol and WebSocket transport checks.
//
// Covers the encrypted 1A/07 head + AES-CTR slices path (with a reference
// implementation for the keystream), head rejection cases, plaintext marker
// and sequence bounds, hex text vs binary frames, bounded WebSocket retries
// with safe user copy, the SDK handshake accept-header check and the
// closeSoftApOnly cleanup command.
//
// All frames are synthetic and the fake device binds 127.0.0.1 on port 0.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';

import '../support/app_test_root.dart';
import '../support/wifi_export_loopback_harness.dart';

late AppTestRoot _root;
HttpOverrides? _previousHttpOverrides;

Directory _appDir() => Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

WifiExportService _service({DeviceCrypto? crypto}) => WifiExportService(
  blePackets: const Stream<DecodedPacket>.empty(),
  bleWrite: (_) async {},
  crypto: crypto,
  fileDoneGrace: Duration.zero,
);

Uint8List _bytes(int length, int seed) => Uint8List.fromList([
  for (var i = 0; i < length; i++) (seed + i * 13) & 0xFF,
]);

Uint8List _encryptedFileKey(
  Uint8List sessionKey,
  Uint8List sessionNonce,
  Uint8List fileKey,
) {
  final plain = Uint8List.fromList([
    ...utf8.encode(DeviceCrypto.fileKeyMagic),
    ...fileKey,
  ]);
  final encrypted = DeviceCrypto.aesCtrDecrypt(
    data: plain,
    key: sessionKey,
    iv: sessionNonce,
  );
  if (encrypted == null) {
    throw StateError('reference encryption of the file key failed');
  }
  return encrypted;
}

Uint8List _plaintextFrame(int seq) => Uint8List.fromList([
  for (var i = 0; i < 160; i++) (seq * 37 + i * 11 + 5) & 0xFF,
]);

/// Reference AES-CTR encryption: counter block is nonce[0..12) and
/// big-endian `seq * 10`, matching the export decryptor.
Uint8List _referenceEncrypt({
  required Uint8List plaintext,
  required Uint8List fileKey,
  required Uint8List nonce,
  required int seq,
}) {
  final iv = Uint8List(16);
  iv.setRange(0, 12, nonce);
  final counter = seq * 10;
  iv[12] = (counter >> 24) & 0xFF;
  iv[13] = (counter >> 16) & 0xFF;
  iv[14] = (counter >> 8) & 0xFF;
  iv[15] = counter & 0xFF;
  final cipher = SICStreamCipher(AESEngine())
    ..init(true, ParametersWithIV(KeyParameter(fileKey), iv));
  final out = Uint8List(plaintext.length);
  cipher.processBytes(plaintext, 0, plaintext.length, out, 0);
  return out;
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => (b & 0xFF).toRadixString(16).padLeft(2, '0')).join();

bool _hasHeaderEnd(List<int> bytes) {
  for (var i = 0; i + 3 < bytes.length; i++) {
    if (bytes[i] == 13 &&
        bytes[i + 1] == 10 &&
        bytes[i + 2] == 13 &&
        bytes[i + 3] == 10) {
      return true;
    }
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_decrypt_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    await _clearRoot();
  });

  tearDown(() async {
    HttpOverrides.global = _previousHttpOverrides;
  });

  test(
    'encrypted export matches reference AES-CTR plaintext and drops a retransmitted slice',
    () async {
      const fileId = 1718000101;
      final sessionKey = _bytes(32, 0x10);
      final sessionNonce = _bytes(16, 0x40);
      final nonce = _bytes(16, 0x80);
      final fileKey = _bytes(32, 0xA0);
      final encryptedFileKey = _encryptedFileKey(
        sessionKey,
        sessionNonce,
        fileKey,
      );
      final plain0 = _plaintextFrame(0);
      final plain1 = _plaintextFrame(1);
      final cipher0 = _referenceEncrypt(
        plaintext: plain0,
        fileKey: fileKey,
        nonce: nonce,
        seq: 0,
      );
      final cipher1 = _referenceEncrypt(
        plaintext: plain1,
        fileKey: fileKey,
        nonce: nonce,
        seq: 1,
      );
      final head = keyedHeadPayload(
        fileId: fileId,
        fileSize: 332,
        nonce: nonce,
        encryptedFileKey: encryptedFileKey,
        sessionNonce: sessionNonce,
      );
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          if (id != fileId) return;
          session
            ..send(rxFrame(RxCmd.transportType, RxCmd.fileHeadId, head))
            ..send(rxFrame(
              RxCmd.transportType,
              RxCmd.fileSliceId,
              encryptedSlicePayload(0, cipher0),
            ))
            // Byte-identical retransmit of seq 0: must be counted once.
            ..send(rxFrame(
              RxCmd.transportType,
              RxCmd.fileSliceId,
              encryptedSlicePayload(0, cipher0),
            ))
            ..send(rxFrame(
              RxCmd.transportType,
              RxCmd.fileSliceId,
              encryptedSlicePayload(1, cipher1),
            ))
            ..send(rxFrame(RxCmd.transportType, RxCmd.fileDoneId, const []));
        },
      );
      addTearDown(device.close);
      final crypto = DeviceCrypto()..sessionKey = sessionKey;
      final service = _service(crypto: crypto);
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: fileId, sizeBytes: 40)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));

      expect(saved, [_root.exportPath(fileId)]);
      final bytes = await File(saved.single).readAsBytes();
      expect(bytes, orderedEquals([...plain0, ...plain1]));
      expect(File('${saved.single}.part').existsSync(), isFalse);
      expect(crypto.hasFileDecryptor('$fileId'), isFalse);
      expect(await _journalFile().exists(), isFalse);
    },
  );

  test(
    'a keyed head for another file id fails closed without installing a decryptor',
    () async {
      const requestedId = 1718000201;
      const otherId = 1718000202;
      final sessionKey = _bytes(32, 0x11);
      final sessionNonce = _bytes(16, 0x41);
      final nonce = _bytes(16, 0x81);
      final fileKey = _bytes(32, 0xA1);
      final encryptedFileKey = _encryptedFileKey(
        sessionKey,
        sessionNonce,
        fileKey,
      );
      final cipher = _referenceEncrypt(
        plaintext: _plaintextFrame(0),
        fileKey: fileKey,
        nonce: nonce,
        seq: 0,
      );
      final otherHead = keyedHeadPayload(
        fileId: otherId,
        fileSize: 166,
        nonce: nonce,
        encryptedFileKey: encryptedFileKey,
        sessionNonce: sessionNonce,
      );
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          session
            ..send(rxFrame(RxCmd.transportType, RxCmd.fileHeadId, otherHead))
            ..send(rxFrame(
              RxCmd.transportType,
              RxCmd.fileSliceId,
              encryptedSlicePayload(0, cipher),
            ));
        },
      );
      addTearDown(device.close);
      final crypto = DeviceCrypto()..sessionKey = sessionKey;
      final service = _service(crypto: crypto);
      addTearDown(service.dispose);

      await expectLater(
        service.transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: requestedId, sizeBytes: 20)],
          useSsl: false,
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('其他文件'),
          ),
        ),
      );

      final path = _root.exportPath(requestedId);
      expect(File(path).existsSync(), isFalse);
      expect(File('$path.part').existsSync(), isFalse);
      expect(crypto.hasFileDecryptor('$otherId'), isFalse);
      expect(crypto.exportFileKey('$otherId'), isNull);
      expect(crypto.hasFileDecryptor('$requestedId'), isFalse);
    },
  );

  test('a head errorCode 1 fails closed and clears the decryptor', () async {
    const fileId = 1718000301;
    final sessionKey = _bytes(32, 0x12);
    final sessionNonce = _bytes(16, 0x42);
    final nonce = _bytes(16, 0x82);
    final fileKey = _bytes(32, 0xA2);
    final encryptedFileKey = _encryptedFileKey(
      sessionKey,
      sessionNonce,
      fileKey,
    );
    final head = keyedHeadPayload(
      fileId: fileId,
      fileSize: 166,
      nonce: nonce,
      encryptedFileKey: encryptedFileKey,
      sessionNonce: sessionNonce,
      errorCode: 1,
    );
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) async {
        session.send(rxFrame(RxCmd.transportType, RxCmd.fileHeadId, head));
      },
    );
    addTearDown(device.close);
    final crypto = DeviceCrypto()..sessionKey = sessionKey;
    final service = _service(crypto: crypto);
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('找不到文件'),
        ),
      ),
    );

    final path = _root.exportPath(fileId);
    expect(File(path).existsSync(), isFalse);
    expect(File('$path.part').existsSync(), isFalse);
    expect(
      crypto.hasFileDecryptor('$fileId'),
      isFalse,
      reason: 'a rejected head must clear the decryptor it just installed',
    );
  });

  test('a head errorCode 3 still saves the decrypted file', () async {
    const fileId = 1718000401;
    final sessionKey = _bytes(32, 0x13);
    final sessionNonce = _bytes(16, 0x43);
    final nonce = _bytes(16, 0x83);
    final fileKey = _bytes(32, 0xA3);
    final encryptedFileKey = _encryptedFileKey(
      sessionKey,
      sessionNonce,
      fileKey,
    );
    final plain0 = _plaintextFrame(0);
    final cipher0 = _referenceEncrypt(
      plaintext: plain0,
      fileKey: fileKey,
      nonce: nonce,
      seq: 0,
    );
    final head = keyedHeadPayload(
      fileId: fileId,
      fileSize: 166,
      nonce: nonce,
      encryptedFileKey: encryptedFileKey,
      sessionNonce: sessionNonce,
      errorCode: 3,
    );
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) async {
        session
          ..send(rxFrame(RxCmd.transportType, RxCmd.fileHeadId, head))
          ..send(rxFrame(
            RxCmd.transportType,
            RxCmd.fileSliceId,
            encryptedSlicePayload(0, cipher0),
          ))
          ..send(rxFrame(RxCmd.transportType, RxCmd.fileDoneId, const []));
      },
    );
    addTearDown(device.close);
    final crypto = DeviceCrypto()..sessionKey = sessionKey;
    final service = _service(crypto: crypto);
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));

    expect(saved, [_root.exportPath(fileId)]);
    expect(await File(saved.single).readAsBytes(), orderedEquals(plain0));
    expect(File('${saved.single}.part').existsSync(), isFalse);
    expect(crypto.hasFileDecryptor('$fileId'), isFalse);
  });

  test('plaintext slices without the 0xbc marker fail closed', () async {
    const fileId = 1718000501;
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) async {
        session
          ..send(rxFrame(
            RxCmd.transportType,
            RxCmd.fileHeadId,
            shortHeadPayload(id, 166),
          ))
          ..send(rxFrame(
            RxCmd.transportType,
            RxCmd.fileSliceId,
            plainSlicePayload(0, marker: 0x00),
          ))
          ..send(rxFrame(RxCmd.transportType, RxCmd.fileDoneId, const []));
      },
    );
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('未解密'),
        ),
      ),
    );

    final path = _root.exportPath(fileId);
    expect(File(path).existsSync(), isFalse);
    expect(File('$path.part').existsSync(), isFalse);
  });

  test('a slice beyond the announced frame count fails closed', () async {
    const fileId = 1718000601;
    final device = await ScriptedWifiDevice.start(
      onRequest: (session, id) async {
        session
          ..send(rxFrame(
            RxCmd.transportType,
            RxCmd.fileHeadId,
            shortHeadPayload(id, 166),
          ))
          ..send(rxFrame(
            RxCmd.transportType,
            RxCmd.fileSliceId,
            plainSlicePayload(1),
          ))
          ..send(rxFrame(RxCmd.transportType, RxCmd.fileDoneId, const []));
      },
    );
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    await expectLater(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('超出文件长度'),
        ),
      ),
    );

    final path = _root.exportPath(fileId);
    expect(File(path).existsSync(), isFalse);
    expect(File('$path.part').existsSync(), isFalse);
  });

  test(
    'hex text frames are accepted while control texts and non-transport frames are ignored',
    () async {
      const fileId = 1718000701;
      final expected = <int>[0xbc, ...List<int>.filled(159, 1)];
      final device = await ScriptedWifiDevice.start(
        onRequest: (session, id) async {
          session
            ..sendText('ACK')
            ..sendText('OK')
            ..sendText('PONG')
            ..sendText('hi')
            // Hex-encoded non-transport frame and binary non-transport frame.
            ..sendText(_toHex(rxFrame(
              RxCmd.audioType,
              RxCmd.audioControlId,
              const [0x01],
            )))
            ..send(rxFrame(
              RxCmd.audioType,
              RxCmd.audioControlId,
              const [0x01],
            ))
            // Hex-encoded head, slice and done frames.
            ..sendText(_toHex(rxFrame(
              RxCmd.transportType,
              RxCmd.fileHeadId,
              shortHeadPayload(id, 166),
            )))
            ..sendText(_toHex(rxFrame(
              RxCmd.transportType,
              RxCmd.fileSliceId,
              plainSlicePayload(0),
            )))
            ..send(rxFrame(
              RxCmd.audioType,
              RxCmd.audioControlId,
              const [0x02],
            ))
            ..sendText(_toHex(rxFrame(
              RxCmd.transportType,
              RxCmd.fileDoneId,
              const [],
            )));
        },
      );
      addTearDown(device.close);
      final service = _service();
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));

      expect(saved, [_root.exportPath(fileId)]);
      final bytes = await File(saved.single).readAsBytes();
      expect(bytes, orderedEquals(expected));
      expect(File('${saved.single}.part').existsSync(), isFalse);
    },
  );

  test(
    'a rejecting HTTP server exhausts three WebSocket attempts with safe error copy',
    () async {
      const fileId = 1718000801;
      final rejecting = await startRejectingHttpServer();
      addTearDown(rejecting.close);
      final service = _service();
      addTearDown(service.dispose);

      Object? failure;
      try {
        await service
            .transferFiles(
              endpoint: rejecting.endpoint,
              files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
              useSsl: false,
            )
            .timeout(const Duration(seconds: 15));
      } catch (error) {
        failure = error;
      }

      expect(failure, isA<StateError>());
      expect(
        (failure! as StateError).message,
        contains('WebSocket connect failed'),
      );
      expect(rejecting.connections, 3);
      expect(service.current.phase, ExportPhase.error);
      const safeCopy = '无法连接设备热点，导出没有开始。请确认已加入设备热点后重新导出。';
      expect(service.current.error, safeCopy);
      expect(service.current.error, wifiExportErrorText(failure));
      expect(service.current.error, isNot(contains('HTTP 400')));
      expect(service.current.error, isNot(contains('SocketException')));
      expect(service.current.error, isNot(contains('WebSocket')));
      final path = _root.exportPath(fileId);
      expect(File(path).existsSync(), isFalse);
      expect(File('$path.part').existsSync(), isFalse);
    },
  );

  test(
    'connectSdkWebSocket rejects a 101 response with an invalid accept header',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      addTearDown(() async {
        for (final socket in sockets) {
          socket.destroy();
        }
        await server.close();
      });
      server.listen((socket) {
        sockets.add(socket);
        final pending = <int>[];
        var replied = false;
        socket.listen(
          (data) {
            if (replied) return;
            pending.addAll(data);
            if (!_hasHeaderEnd(pending)) return;
            replied = true;
            socket.write(
              'HTTP/1.1 101 Switching Protocols\r\n'
              'Upgrade: websocket\r\n'
              'Connection: Upgrade\r\n'
              'Sec-WebSocket-Accept: invalid\r\n'
              'Content-Length: 0\r\n'
              '\r\n',
            );
            unawaited(() async {
              try {
                await socket.flush();
                await socket.close();
              } catch (_) {}
            }());
          },
          onError: (Object _) {},
        );
      });
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      await expectLater(
        WifiExportService.connectSdkWebSocket(
          'ws://127.0.0.1:${server.port}',
          client,
        ),
        throwsA(
          isA<WebSocketException>().having(
            (error) => error.message,
            'message',
            contains('Sec-WebSocket-Accept'),
          ),
        ),
      );
    },
  );

  test(
    'closeSoftApOnly sends closeWifiMode and tolerates a BLE write failure',
    () async {
      final frames = <List<int>>[];
      final normal = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (frame) async {
          frames.add(List<int>.of(frame));
        },
      );
      addTearDown(normal.dispose);

      await normal.closeSoftApOnly();
      expect(frames, hasLength(1));
      expect(frames.single, orderedEquals(DeviceCommands.closeWifiMode()));

      var calls = 0;
      final failing = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (frame) async {
          calls++;
          throw StateError('ble write failed');
        },
      );
      addTearDown(failing.dispose);

      await expectLater(failing.closeSoftApOnly(), completes);
      expect(calls, 1);
    },
  );
}
