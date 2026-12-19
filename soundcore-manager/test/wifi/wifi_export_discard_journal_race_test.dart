// Adversarial timing cases for discardPendingBatch vs an in-flight commit
// journal write.
//
// Correct behavior asserted here:
//   * discarding a pending batch while a commit journal write is already in
//     flight must keep the journal cleared: the in-flight commit may neither
//     rewrite the journal file nor resurrect the in-memory plan, so a later
//     transfer failure does not bring the discarded resume plan back;
//   * a concurrent load() must not sweep the temporary sibling of an actively
//     writing journal, because deleting it fails the atomic write and aborts
//     a transfer that was never cancelled.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;

Directory _appDir() => Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

Directory _exportsDir() => _root.exportsDir;

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

List<File> _tmpFiles(Directory dir) {
  if (!dir.existsSync()) return const [];
  return dir
      .listSync(followLinks: false)
      .whereType<File>()
      .where(
        (file) =>
            p
                .basename(file.path)
                .startsWith('${WifiExportJournalStore.fileName}.') &&
            file.path.endsWith('.tmp'),
      )
      .toList();
}

class _DeviceSession {
  _DeviceSession(this._socket);

  final WebSocket _socket;

  void send(List<int> frame) {
    if (_socket.readyState == WebSocket.open) _socket.add(frame);
  }

  Future<void> close() async {
    try {
      await _socket.close();
    } catch (_) {}
  }
}

class _LoopbackDevice {
  _LoopbackDevice._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  final List<WebSocket> _sockets = [];
  int connections = 0;
  final List<int> requestedFileIds = [];
  bool _closed = false;

  static Future<_LoopbackDevice> start(
    Future<void> Function(_DeviceSession session, int fileId)? onRequest,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = _LoopbackDevice._(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((request) {
      device.connections++;
      unawaited(() async {
        try {
          final ws = await WebSocketTransformer.upgrade(request);
          device._sockets.add(ws);
          ws.listen(
            (message) {
              if (device._closed || message is! String) return;
              final fileId = _requestFileId(message);
              if (fileId == null) return;
              device.requestedFileIds.add(fileId);
              final handler =
                  onRequest ?? (session, id) => _serveFile(session, id);
              unawaited(
                handler(_DeviceSession(ws), fileId).catchError((Object _) {}),
              );
            },
            onError: (Object _) {},
            cancelOnError: false,
          );
        } catch (_) {
          // The peer may close before the upgrade finishes.
        }
      }());
    });
    return device;
  }

  Future<void> close() async {
    _closed = true;
    for (final socket in _sockets) {
      try {
        await socket.close();
      } catch (_) {}
    }
    await _server.close(force: true);
  }
}

Future<void> _serveFile(_DeviceSession session, int fileId) async {
  session.send(
    _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)),
  );
  session.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
  session.send(_rxFrame(0x1A, 0x0A, const []));
}

int? _requestFileId(String message) {
  final cleaned = message.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (cleaned.length != 36) return null;
  final bytes = <int>[
    for (var i = 0; i < 18; i++)
      int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16),
  ];
  if (bytes[5] != 0x1A || bytes[6] != 0x07) return null;
  return bytes[13] | (bytes[14] << 8) | (bytes[15] << 16) | (bytes[16] << 24);
}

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

Uint8List _shortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  return payload;
}

Uint8List _plainSlicePayload(int seq) {
  final payload = Uint8List(166);
  _writeU32(payload, 0, seq);
  payload[4] = 0;
  payload[5] = 0xbc;
  payload.fillRange(6, 166, seq + 1);
  return payload;
}

void _writeU32(Uint8List target, int offset, int value) {
  target[offset] = value & 0xFF;
  target[offset + 1] = (value >> 8) & 0xFF;
  target[offset + 2] = (value >> 16) & 0xFF;
  target[offset + 3] = (value >> 24) & 0xFF;
}

/// Journal store that pauses a chosen write call *before* it touches disk, so
/// the test can land a discard while [_recordCommit] is awaiting the write.
class _GateBeforeWriteStore extends WifiExportJournalStore {
  _GateBeforeWriteStore({
    required this.gateWriteCall,
    required Future<File> Function() resolveFile,
    required Future<Directory> Function() resolveTargetDir,
  }) : super(resolveFile: resolveFile, resolveTargetDir: resolveTargetDir);

  final int gateWriteCall;
  final Completer<void> writeEntered = Completer<void>();
  final Completer<void> writeRelease = Completer<void>();
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    if (call == gateWriteCall) {
      if (!writeEntered.isCompleted) writeEntered.complete();
      await writeRelease.future;
    }
    await super.write(plan);
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    await super.clear();
  }
}

WifiExportService _service({WifiExportJournalStore? journal}) =>
    WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
      journal: journal,
      fileDoneGrace: Duration.zero,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_discard_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test(
    'discard during an in-flight commit journal write must keep the journal cleared',
    () async {
      const first = 1717000101;
      const second = 1717000102;
      final firstPath = _root.exportPath(first);
      final secondPath = _root.exportPath(second);

      final store = _GateBeforeWriteStore(
        gateWriteCall: 2,
        resolveFile: () async => _journalFile(),
        resolveTargetDir: () async => _exportsDir(),
      );
      final secondRequested = Completer<void>();
      final device = await _LoopbackDevice.start((session, fileId) async {
        if (fileId == second) {
          if (!secondRequested.isCompleted) secondRequested.complete();
          // Drop the link without sending any bytes so the second file fails
          // the export after the first file's commit was already in flight.
          await session.close();
          return;
        }
        await _serveFile(session, first);
      });
      addTearDown(device.close);
      final service = _service(journal: store);
      addTearDown(service.dispose);

      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [
          OfflineFileEntry(fileId: first, sizeBytes: 20),
          OfflineFileEntry(fileId: second, sizeBytes: 20),
        ],
        useSsl: false,
      );
      await store.writeEntered.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 2);
      // The first commit has captured the plan and is awaiting its journal
      // write; discard the batch right inside that window.
      await service.discardPendingBatch().timeout(
        const Duration(seconds: 5),
      );
      expect(store.clearCalls, 1);
      expect(await _journalFile().exists(), isFalse);

      store.writeRelease.complete();
      Object? transferError;
      try {
        await transfer.timeout(const Duration(seconds: 8));
      } catch (error) {
        transferError = error;
      }
      await pumpEventQueue();
      expect(transferError, isNotNull, reason: 'second file link drop must fail');
      await secondRequested.future.timeout(const Duration(seconds: 2));

      // The discarded batch must stay discarded: the in-flight commit may not
      // recreate the journal and the plan may not reappear after the failure.
      expect(
        await _journalFile().exists(),
        isFalse,
        reason: 'in-flight commit rewritten after discardPendingBatch',
      );
      final pending = await service.pendingBatch();
      expect(
        pending,
        isNull,
        reason: 'discarded resume plan resurrected by in-flight commit',
      );
      expect(await File(firstPath).length(), 160);
      expect(File(secondPath).existsSync(), isFalse);
    },
  );

  test(
    'load during an in-flight journal write must not sweep its temporary file',
    () async {
      final store = WifiExportJournalStore(
        resolveFile: () async => _journalFile(),
        resolveTargetDir: () async => _exportsDir(),
      );
      final items = <WifiExportPlanItem>[
        for (var i = 1; i <= 60000; i++)
          WifiExportPlanItem(fileId: 1717000200 + i, payloadBytes: 160),
      ];
      final plan = WifiExportPlan(
        targetDir: _exportsDir().path,
        items: items,
      );

      final writeFuture = store.write(plan);
      var sawTemp = false;
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline)) {
        if (_tmpFiles(_appDir()).isNotEmpty) {
          sawTemp = true;
          break;
        }
        await Future<void>.delayed(Duration.zero);
      }
      expect(sawTemp, isTrue, reason: 'atomic write never exposed a temp file');

      // A concurrent read must leave the active writer's temp alone.
      expect(await store.load(), anyOf(isNull, isA<WifiExportPlan>()));

      Object? writeError;
      try {
        await writeFuture.timeout(const Duration(seconds: 10));
      } catch (error) {
        writeError = error;
      }
      expect(
        writeError,
        isNull,
        reason: 'load swept the in-flight journal temp: $writeError',
      );
      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(loaded!.items.length, items.length);
      expect(loaded.items.last.fileId, items.last.fileId);
      expect(_tmpFiles(_appDir()), isEmpty);
    },
  );
}
