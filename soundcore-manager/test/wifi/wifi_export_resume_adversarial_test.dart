// Adversarial timing and failure cases for resumable Wi-Fi batch export.
//
// Each loopback device binds an ephemeral port on 127.0.0.1 and speaks the
// same head, slice and done frames as the recorder. The cases attack the
// journal/service boundary: query calls that must stay read-only, discarding
// while a transfer is in flight, cancelling inside the commit bookkeeping
// window, journal clear failures, stale foreign plans and duplicate manifests.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;

Directory _appDir() => Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

Future<void> _writeExport(int fileId, List<int> bytes) async {
  final file = File(_root.exportPath(fileId));
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

Future<void> _waitUntil(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (condition()) return;
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

const _stillRunning = _PendingOutcome();

class _PendingOutcome {
  const _PendingOutcome();
}

Future<Object?> _outcomeOf(Future<List<String>> future, Duration limit) {
  final result = Completer<Object?>();
  future.then<void>(
    (saved) {
      if (!result.isCompleted) result.complete(saved);
    },
    onError: (Object error) {
      if (!result.isCompleted) result.complete(error);
    },
  );
  return result.future.timeout(limit, onTimeout: () => _stillRunning);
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

Future<void> _serveFile(
  _DeviceSession session,
  int fileId, {
  int frames = 1,
  int? headFrames,
  bool closeAfter = false,
}) async {
  session.send(
    _rxFrame(
      0x1A,
      0x07,
      _shortHeadPayload(fileId, (headFrames ?? frames) * 166),
    ),
  );
  for (var seq = 0; seq < frames; seq++) {
    session.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(seq)));
  }
  if (!closeAfter) {
    session.send(_rxFrame(0x1A, 0x0A, const []));
  } else {
    await session.close();
  }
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

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class _GateJournalStore extends WifiExportJournalStore {
  _GateJournalStore({this.gateWriteCall});

  final int? gateWriteCall;
  final Completer<void> writeEntered = Completer<void>();
  final Completer<void> writeRelease = Completer<void>();
  int loadCalls = 0;
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<WifiExportPlan?> load() {
    loadCalls++;
    return super.load();
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    if (gateWriteCall == call) {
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

class _FailClearJournalStore extends WifiExportJournalStore {
  bool hang = false;
  final Completer<void> hangGate = Completer<void>();
  int loadCalls = 0;
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<WifiExportPlan?> load() {
    loadCalls++;
    return super.load();
  }

  @override
  Future<void> write(WifiExportPlan plan) {
    writeCalls++;
    return super.write(plan);
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    if (hang) {
      await hangGate.future;
      return;
    }
    throw StateError('journal clear failed');
  }
}

class _MemoryJournalStore extends WifiExportJournalStore {
  WifiExportPlan? stored;
  final List<WifiExportPlan> written = [];
  bool throwOnClear = false;
  Completer<void>? hangClear;
  int loadCalls = 0;
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<WifiExportPlan?> load() async {
    loadCalls++;
    return stored;
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    writeCalls++;
    written.add(plan);
    stored = plan;
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    if (throwOnClear) throw StateError('journal clear failed');
    final hang = hangClear;
    if (hang != null) {
      await hang.future;
      return;
    }
    stored = null;
  }
}

WifiExportService _service({WifiExportJournalStore? journal}) =>
    WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
      journal: journal,
      fileDoneGrace: Duration.zero,
    );

WifiExportPlan _plan(List<WifiExportPlanItem> items) =>
    WifiExportPlan(targetDir: _root.exportsDir.path, items: items);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_resume_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test(
    'pendingBatch trims stale records without rewriting the journal',
    () async {
      const stale = 1717000001;
      const pending = 1717000002;
      await _writeExport(stale, List<int>.filled(7, 0x55));
      await WifiExportJournalStore().write(
        _plan(const [
          WifiExportPlanItem(
            fileId: stale,
            payloadBytes: 160,
            committedBytes: 160,
          ),
          WifiExportPlanItem(fileId: pending, payloadBytes: 320),
        ]),
      );
      final before = await _journalFile().readAsBytes();

      final service = _service();
      addTearDown(service.dispose);
      final result = await service.pendingBatch();
      expect(result, isNotNull);
      expect(result!.totalFiles, 2);
      expect(result.remainingItems.map((item) => item.fileId), [
        stale,
        pending,
      ]);
      expect(
        result.remainingItems.every((item) => item.committedBytes == null),
        isTrue,
      );
      expect(await _journalFile().readAsBytes(), before);
      final tmpLeftovers = _appDir()
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.tmp'))
          .toList();
      expect(tmpLeftovers, isEmpty);
    },
  );

  test('pendingBatch self-heals an empty journal without connecting', () async {
    await WifiExportJournalStore().write(_plan(const []));
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    expect(await service.pendingBatch(), isNull);
    expect(await _journalFile().exists(), isFalse);
    final saved = await service
        .continuePendingBatchTo(device.endpoint, useSsl: false)
        .timeout(const Duration(seconds: 3));
    expect(saved, isEmpty);
    expect(device.connections, 0);
  });

  test(
    'pendingBatch clear failures stay quiet and keep the all-done plan',
    () async {
      const fileId = 1717000011;
      await _writeExport(fileId, List<int>.filled(160, 0x2b));
      final failing = _MemoryJournalStore()
        ..stored = _plan(const [
          WifiExportPlanItem(
            fileId: fileId,
            payloadBytes: 160,
            committedBytes: 160,
          ),
        ])
        ..throwOnClear = true;
      final failingService = _service(journal: failing);
      addTearDown(failingService.dispose);

      expect(await failingService.pendingBatch(), isNull);
      expect(failing.clearCalls, 1);
      expect(failing.stored, isNotNull);

      final hanging = _MemoryJournalStore()
        ..stored = _plan(const [
          WifiExportPlanItem(
            fileId: fileId,
            payloadBytes: 160,
            committedBytes: 160,
          ),
        ])
        ..hangClear = Completer<void>();
      addTearDown(() {
        final gate = hanging.hangClear;
        if (gate != null && !gate.isCompleted) gate.complete();
      });
      final hangingService = _service(journal: hanging);
      addTearDown(hangingService.dispose);
      final watch = Stopwatch()..start();
      final result = await hangingService.pendingBatch().timeout(
        const Duration(seconds: 5),
      );
      watch.stop();
      expect(result, isNull);
      expect(hanging.clearCalls, 1);
      expect(hanging.stored, isNotNull);
      expect(
        watch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    },
  );

  test('discarding during an in-flight resume keeps files but stops journal writes', () async {
    const first = 1717000021;
    const second = 1717000022;
    final firstPath = _root.exportPath(first);
    final secondPath = _root.exportPath(second);
    final firstBytes = List<int>.filled(160, 0x51);
    await _writeExport(first, firstBytes);
    await WifiExportJournalStore().write(
      _plan(const [
        WifiExportPlanItem(
          fileId: first,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(fileId: second, payloadBytes: 160),
      ]),
    );

    final serveGate = Completer<void>();
    final device = await _LoopbackDevice.start((session, fileId) async {
      if (fileId != second) return;
      await serveGate.future;
      await _serveFile(session, second);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final transfer = service.continuePendingBatchTo(
      device.endpoint,
      useSsl: false,
    );
    await _waitUntil(
      () => device.requestedFileIds.contains(second),
      reason: 'second file requested during resume',
    );
    await service.discardPendingBatch();
    expect(await _journalFile().exists(), isFalse);

    serveGate.complete();
    final saved = await transfer.timeout(const Duration(seconds: 8));
    await pumpEventQueue();
    expect(saved, [firstPath, secondPath]);
    expect(device.requestedFileIds, [second]);
    expect(await File(firstPath).readAsBytes(), firstBytes);
    expect(await File(secondPath).length(), 160);
    expect(await _journalFile().exists(), isFalse);
    expect(await service.pendingBatch(), isNull);
  });

  test(
    'discard failures propagate and keep the journal for a later query',
    () async {
      const fileId = 1717000031;
      await WifiExportJournalStore().write(
        _plan(const [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)]),
      );
      final failing = _FailClearJournalStore();
      final service = _service(journal: failing);
      addTearDown(service.dispose);

      await expectLater(
        service.discardPendingBatch(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'journal clear failed',
          ),
        ),
      );
      expect(failing.clearCalls, 1);
      expect(await _journalFile().exists(), isTrue);
      final pending = await service.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingItems.single.fileId, fileId);
      expect(failing.loadCalls, greaterThanOrEqualTo(1));

      final hanging = _FailClearJournalStore()..hang = true;
      addTearDown(() {
        if (!hanging.hangGate.isCompleted) hanging.hangGate.complete();
      });
      final hangingService = _service(journal: hanging);
      addTearDown(hangingService.dispose);
      final watch = Stopwatch()..start();
      await expectLater(
        hangingService.discardPendingBatch(),
        throwsA(isA<TimeoutException>()),
      );
      watch.stop();
      expect(hanging.clearCalls, 1);
      expect(await _journalFile().exists(), isTrue);
      expect(
        watch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      expect(await hangingService.pendingBatch(), isNotNull);
      await WifiExportJournalStore().clear();
    },
  );

  test(
    'cancel inside the commit journal write leaves a self-healing record',
    () async {
      const fileId = 1717000041;
      final path = _root.exportPath(fileId);
      final partPath = '$path.part';
      final device1 = await _LoopbackDevice.start((session, id) async {
        await _serveFile(session, id);
      });
      addTearDown(device1.close);
      final store = _GateJournalStore(gateWriteCall: 2);
      final service = _service(journal: store);
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final transfer = service.transferFiles(
        endpoint: device1.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      );
      await store.writeEntered.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 2);
      expect(File(partPath).existsSync(), isTrue);
      expect(File(path).existsSync(), isFalse);

      await service.cancel();
      store.writeRelease.complete();
      final saved = await transfer.timeout(const Duration(seconds: 6));
      await pumpEventQueue();

      expect(saved, isEmpty);
      expect(File(path).existsSync(), isFalse);
      expect(File(partPath).existsSync(), isFalse);
      expect(store.clearCalls, 0);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);
      expect(service.current.phase, ExportPhase.idle);

      final reloaded = await WifiExportJournalStore().load();
      expect(reloaded, isNotNull);
      expect(reloaded!.items.single.committedBytes, 160);
      expect(reloaded.items.single.isCommitted, isTrue);

      final probe = _service();
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingCount, 1);
      expect(pending.remainingItems.single.committedBytes, isNull);
      expect(await _journalFile().exists(), isTrue);

      final device2 = await _LoopbackDevice.start((session, id) async {
        await _serveFile(session, id);
      });
      addTearDown(device2.close);
      final saved2 = await probe
          .continuePendingBatchTo(device2.endpoint, useSsl: false)
          .timeout(const Duration(seconds: 8));
      expect(device2.requestedFileIds, [fileId]);
      expect(saved2, [path]);
      expect(await File(path).length(), 160);
      expect(await probe.pendingBatch(), isNull);
      expect(await _journalFile().exists(), isFalse);
    },
  );

  test(
    'a duplicate manifest fails closed before touching the device',
    () async {
      const fileId = 1717000051;
      final device = await _LoopbackDevice.start((session, id) async {
        await _serveFile(session, id);
      });
      addTearDown(device.close);
      final store = _MemoryJournalStore();
      final service = _service(journal: store);
      addTearDown(service.dispose);

      final outcome = await _outcomeOf(
        service.transferFiles(
          endpoint: device.endpoint,
          files: [
            OfflineFileEntry(fileId: fileId, sizeBytes: 20),
            OfflineFileEntry(fileId: fileId, sizeBytes: 40),
          ],
          useSsl: false,
        ),
        const Duration(seconds: 4),
      );

      expect(outcome, isNot(same(_stillRunning)));
      expect(outcome, isA<WifiExportFailure>());
      expect(wifiExportErrorText(outcome), wifiExportGenericText);
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.error, wifiExportGenericText);
      expect(device.connections, 0);
      expect(store.writeCalls, 0);
      expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
      expect(File('${_root.exportPath(fileId)}.part').existsSync(), isFalse);
    },
  );

  test(
    'a foreign-target journal cannot mark a current manifest complete',
    () async {
      const fileId = 1717000061;
      final path = _root.exportPath(fileId);
      final oldBytes = List<int>.filled(160, 0x11);
      await _writeExport(fileId, oldBytes);
      final foreignTarget = p.join(_root.root.path, 'some-other-target');
      final store = _MemoryJournalStore()
        ..stored = WifiExportPlan(
          targetDir: foreignTarget,
          items: const [
            WifiExportPlanItem(
              fileId: fileId,
              payloadBytes: 160,
              committedBytes: 160,
            ),
          ],
        );
      final device = await _LoopbackDevice.start((session, id) async {
        await _serveFile(session, id);
      });
      addTearDown(device.close);
      final service = _service(journal: store);
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));

      expect(device.requestedFileIds, [fileId]);
      expect(saved, [path]);
      expect(store.written.first.targetDir, _root.exportsDir.path);
      expect(store.written.first.items.single.committedBytes, isNull);
      final bytes = await File(path).readAsBytes();
      expect(bytes, hasLength(160));
      expect(bytes[0], 0xbc);
      expect(_bytesEqual(bytes, oldBytes), isFalse);
      expect(store.stored, isNull);
      expect(await service.pendingBatch(), isNull);
    },
  );

  test(
    'dispose during an in-flight resume unwinds quietly and keeps journal',
    () async {
      const fileId = 1717000065;
      final path = _root.exportPath(fileId);
      await WifiExportJournalStore().write(
        _plan(const [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)]),
      );
      final serveGate = Completer<void>();
      final device = await _LoopbackDevice.start((session, id) async {
        await serveGate.future;
        await _serveFile(session, id);
      });
      addTearDown(device.close);
      final service = _service();
      final events = <ExportProgress>[];
      final subscription = service.progress.listen(events.add);
      addTearDown(subscription.cancel);

      final transfer = service.continuePendingBatchTo(
        device.endpoint,
        useSsl: false,
      );
      await _waitUntil(
        () => device.requestedFileIds.contains(fileId),
        reason: 'resume request sent before dispose',
      );
      expect(File('$path.part').existsSync(), isTrue);

      await service.dispose().timeout(const Duration(seconds: 2));
      final saved = await transfer.timeout(const Duration(seconds: 6));
      if (!serveGate.isCompleted) serveGate.complete();
      await pumpEventQueue();

      expect(saved, isEmpty);
      expect(File(path).existsSync(), isFalse);
      expect(File('$path.part').existsSync(), isFalse);
      expect(await _journalFile().exists(), isTrue);
      expect(events.where((event) => event.phase == ExportPhase.done), isEmpty);

      final probe = _service();
      addTearDown(probe.dispose);
      final pending = await probe.pendingBatch();
      expect(pending, isNotNull);
      expect(pending!.remainingItems.single.fileId, fileId);
      await WifiExportJournalStore().clear();
    },
  );

  test(
    'a clean link close after complete bytes still commits the resumed file',
    () async {
      const fileId = 1717000071;
      final path = _root.exportPath(fileId);
      final device = await _LoopbackDevice.start((session, id) async {
        await _serveFile(session, id, closeAfter: true);
      });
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

      expect(saved, [path]);
      expect(await File(path).length(), 160);
      expect(File('$path.part').existsSync(), isFalse);
      expect(await _journalFile().exists(), isFalse);
      expect(await service.pendingBatch(), isNull);
    },
  );
}
