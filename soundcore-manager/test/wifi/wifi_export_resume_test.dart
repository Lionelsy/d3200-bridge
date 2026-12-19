// Resumable batch Wi-Fi export: journal seeding, skipped committed files,
// completion cleanup, cancel windows and bounded write failures.
//
// Every loopback WebSocket device binds an ephemeral port on 127.0.0.1 and
// speaks the same 1A/07 head, 1A/08 slice and 1A/0A done frames as the real
// recorder. No real SoftAP, device or fixed port is involved.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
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

Future<void> _writePlan(WifiExportPlan plan) =>
    WifiExportJournalStore().write(plan);

WifiExportPlan _planWith(List<WifiExportPlanItem> items) =>
    WifiExportPlan(targetDir: _root.exportsDir.path, items: items);

Future<void> _deleteRecursively(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      await File(path).delete();
    }
  } catch (_) {}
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
}

Future<void> _serveFile(
  _DeviceSession session,
  int fileId, {
  int frames = 1,
  int? headFrames,
}) async {
  session.send(
    _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, (headFrames ?? frames) * 166)),
  );
  for (var seq = 0; seq < frames; seq++) {
    session.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(seq)));
  }
  session.send(_rxFrame(0x1A, 0x0A, const []));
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

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class _GatedJournalStore extends WifiExportJournalStore {
  Completer<void>? writeEntered;
  Completer<void>? writeRelease;
  Completer<void>? clearEntered;
  Completer<void>? clearRelease;
  Completer<void>? hangClearCompleter;
  bool throwOnClear = false;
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
    writeCalls++;
    final entered = writeEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    final release = writeRelease;
    if (release != null) await release.future;
    await super.write(plan);
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    final entered = clearEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    final release = clearRelease;
    if (release != null) await release.future;
    if (throwOnClear) throw StateError('journal clear failed');
    final hang = hangClearCompleter;
    if (hang != null) {
      await hang.future;
      return;
    }
    await super.clear();
  }
}

class _ThrowingJournalStore extends WifiExportJournalStore {
  _ThrowingJournalStore({this.loadError});

  final Object? loadError;
  int loadCalls = 0;
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<WifiExportPlan?> load() async {
    loadCalls++;
    final error = loadError;
    if (error != null) throw error;
    return null;
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    writeCalls++;
  }

  @override
  Future<void> clear() async {
    clearCalls++;
  }
}

class _HangingLoadStore extends WifiExportJournalStore {
  final Completer<WifiExportPlan?> _load = Completer<WifiExportPlan?>();
  int writeCalls = 0;
  int clearCalls = 0;

  void release() {
    if (!_load.isCompleted) _load.complete(null);
  }

  @override
  Future<WifiExportPlan?> load() => _load.future;

  @override
  Future<void> write(WifiExportPlan plan) async {
    writeCalls++;
  }

  @override
  Future<void> clear() async {
    clearCalls++;
  }
}

class _HangingWriteStore extends WifiExportJournalStore {
  final Completer<void> _write = Completer<void>();
  int loadCalls = 0;
  int clearCalls = 0;

  void release() {
    if (!_write.isCompleted) _write.complete();
  }

  @override
  Future<WifiExportPlan?> load() async {
    loadCalls++;
    return null;
  }

  @override
  Future<void> write(WifiExportPlan plan) => _write.future;

  @override
  Future<void> clear() async {
    clearCalls++;
  }
}

class _ProbeJournalStore extends WifiExportJournalStore {
  WifiExportPlan? stored;
  int writeCalls = 0;
  int clearCalls = 0;
  int? failWriteAt;
  void Function(int call, WifiExportPlan plan)? onWrite;

  @override
  Future<WifiExportPlan?> load() async => stored;

  @override
  Future<void> write(WifiExportPlan plan) async {
    writeCalls++;
    final call = writeCalls;
    onWrite?.call(call, plan);
    if (failWriteAt != null && call == failWriteAt) {
      throw StateError('journal write failed');
    }
    stored = plan;
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    stored = null;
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

WifiExportService _service({
  WifiExportJournalStore? journal,
  Future<void> Function(List<int> frame)? bleWrite,
  Duration fileDoneGrace = Duration.zero,
}) => WifiExportService(
  blePackets: const Stream<DecodedPacket>.empty(),
  bleWrite: bleWrite ?? (_) async {},
  journal: journal,
  fileDoneGrace: fileDoneGrace,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_resume_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test('interrupted batch resumes only remaining files from the journal',
      () async {
    const first = 1712000001;
    const second = 1712000002;
    final firstPath = _root.exportPath(first);
    final secondPath = _root.exportPath(second);

    final device1 = await _LoopbackDevice.start((session, fileId) async {
      if (fileId == first) await _serveFile(session, first);
    });
    addTearDown(device1.close);
    final service1 = _service();
    addTearDown(service1.dispose);

    final transfer1 = service1.transferFiles(
      endpoint: device1.endpoint,
      files: [
        OfflineFileEntry(fileId: first, sizeBytes: 20),
        OfflineFileEntry(fileId: second, sizeBytes: 20),
      ],
      useSsl: false,
    );
    await _waitUntil(
      () => device1.requestedFileIds.contains(second),
      reason: 'second file requested',
    );
    await _waitUntil(
      () => File('$secondPath.part').existsSync(),
      reason: 'second .part exists before cancel',
    );
    await service1.cancel();
    final saved1 = await transfer1.timeout(const Duration(seconds: 6));

    expect(saved1, [firstPath]);
    final firstBytes = await File(firstPath).readAsBytes();
    expect(firstBytes, hasLength(160));
    expect(File(secondPath).existsSync(), isFalse);
    expect(File('$secondPath.part').existsSync(), isFalse);
    expect(_journalFile().existsSync(), isTrue);

    final device2 = await _LoopbackDevice.start((session, fileId) async {
      if (fileId == second) await _serveFile(session, second);
    });
    addTearDown(device2.close);
    final service2 = _service();
    addTearDown(service2.dispose);

    final pending = await service2.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.remainingItems.map((i) => i.fileId), [second]);
    expect(pending.committedPaths, [firstPath]);

    final saved2 = await service2
        .continuePendingBatchTo(device2.endpoint, useSsl: false)
        .timeout(const Duration(seconds: 8));
    expect(device2.requestedFileIds, [second]);
    expect(saved2, [firstPath, secondPath]);
    expect(await File(firstPath).readAsBytes(), firstBytes);
    expect(await File(secondPath).length(), 160);
    expect(File('$secondPath.part').existsSync(), isFalse);
    expect(await service2.pendingBatch(), isNull);
    expect(_journalFile().existsSync(), isFalse);
  });

  test('committed records missing or short on disk are downloaded again',
      () async {
    const missing = 1712000011;
    const short = 1712000012;
    final missingPath = _root.exportPath(missing);
    final shortPath = _root.exportPath(short);
    await _writeExport(short, List<int>.filled(7, 0x55));
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: missing,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(
          fileId: short,
          payloadBytes: 160,
          committedBytes: 160,
        ),
      ]),
    );

    final device = await _LoopbackDevice.start((session, fileId) async {
      await _serveFile(session, fileId);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final pending = await service.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.committedCount, 0);
    expect(
      pending.remainingItems.map((i) => i.fileId).toList(),
      [missing, short],
    );
    expect(pending.remainingItems.every((i) => i.committedBytes == null), isTrue);

    final saved = await service
        .continuePendingBatchTo(device.endpoint, useSsl: false)
        .timeout(const Duration(seconds: 8));
    expect(device.requestedFileIds, [missing, short]);
    expect(saved, [missingPath, shortPath]);
    expect(await File(missingPath).length(), 160);
    final shortBytes = await File(shortPath).readAsBytes();
    expect(shortBytes, hasLength(160));
    expect(shortBytes[0], 0xbc);
    expect(await service.pendingBatch(), isNull);
  });

  test('pendingBatch self-heals a journal whose files are all complete',
      () async {
    const first = 1712000021;
    const second = 1712000022;
    final bytes = List<int>.filled(160, 0x7a);
    await _writeExport(first, bytes);
    await _writeExport(second, bytes);
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: first,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(
          fileId: second,
          payloadBytes: 160,
          committedBytes: 160,
        ),
      ]),
    );

    final service = _service();
    addTearDown(service.dispose);
    expect(await service.pendingBatch(), isNull);
    expect(await _journalFile().exists(), isFalse);
    expect(await File(_root.exportPath(first)).exists(), isTrue);
    expect(await File(_root.exportPath(second)).exists(), isTrue);
  });

  test('continuePendingBatchTo opens no WebSocket when everything is done',
      () async {
    const fileId = 1712000023;
    await _writeExport(fileId, List<int>.filled(160, 0x31));
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: fileId,
          payloadBytes: 160,
          committedBytes: 160,
        ),
      ]),
    );
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .continuePendingBatchTo(device.endpoint, useSsl: false)
        .timeout(const Duration(seconds: 3));
    expect(saved, isEmpty);
    expect(device.connections, 0);
    expect(await _journalFile().exists(), isFalse);
  });

  test('transferFiles short-circuits an all-complete manifest and tears down',
      () async {
    const first = 1712000024;
    const second = 1712000025;
    final firstPath = _root.exportPath(first);
    final secondPath = _root.exportPath(second);
    final bytes = List<int>.filled(160, 0x2a);
    await _writeExport(first, bytes);
    await _writeExport(second, bytes);
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: first,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(
          fileId: second,
          payloadBytes: 160,
          committedBytes: 160,
        ),
      ]),
    );

    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final bleWrites = <List<int>>[];
    final service = _service(
      bleWrite: (frame) async => bleWrites.add(List<int>.from(frame)),
    );
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [
            OfflineFileEntry(fileId: first, sizeBytes: 20),
            OfflineFileEntry(fileId: second, sizeBytes: 20),
          ],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 5));
    await pumpEventQueue();

    expect(saved, [firstPath, secondPath]);
    expect(device.connections, 0);
    expect(await _journalFile().exists(), isFalse);
    final done = events.singleWhere((event) => event.phase == ExportPhase.done);
    expect(done.message, '已导出 2 个文件');
    expect(done.savedPaths, [firstPath, secondPath]);
    expect(done.currentFileIndex, 2);
    expect(done.totalFiles, 2);
    expect(done.error, isNull);
    expect(
      bleWrites.any((frame) => _bytesEqual(frame, DeviceCommands.closeWifiMode())),
      isTrue,
      reason: 'finally still closes the device Wi-Fi mode',
    );
  });

  test('only zero-length manifest entries short-circuit with empty message',
      () async {
    const zeroId = 1712000026;
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final bleWrites = <List<int>>[];
    final service = _service(
      bleWrite: (frame) async => bleWrites.add(List<int>.from(frame)),
    );
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final watch = Stopwatch()..start();
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: zeroId, sizeBytes: 0)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 5));
    watch.stop();
    await pumpEventQueue();

    expect(saved, isEmpty);
    expect(device.connections, 0);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    final done = events.singleWhere((event) => event.phase == ExportPhase.done);
    expect(done.message, '未保存任何文件');
    expect(done.savedPaths, isEmpty);
    expect(await service.pendingBatch(), isNull);
    expect(await _journalFile().exists(), isFalse);
    expect(
      bleWrites.any((frame) => _bytesEqual(frame, DeviceCommands.closeWifiMode())),
      isTrue,
    );
  });

  test('a grow-only 320-byte commit against a 160-byte manifest stays pending',
      () async {
    const fileId = 1712000031;
    final path = _root.exportPath(fileId);
    await _writeExport(fileId, List<int>.filled(320, 0x11));
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: fileId,
          payloadBytes: 160,
          committedBytes: 320,
        ),
      ]),
    );

    final device = await _LoopbackDevice.start((session, id) async {
      if (id == fileId) {
        await _serveFile(session, fileId, frames: 2, headFrames: 2);
      }
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final pending = await service.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.remainingCount, 1);
    expect(pending.remainingItems.single.fileId, fileId);
    expect(pending.remainingItems.single.committedBytes, isNull);
    expect(pending.committedPaths, isEmpty);

    final saved = await service
        .continuePendingBatchTo(device.endpoint, useSsl: false)
        .timeout(const Duration(seconds: 8));
    expect(device.requestedFileIds, [fileId]);
    expect(saved, [path]);
    expect(await File(path).length(), 320);
    expect((await File(path).readAsBytes())[0], 0xbc);

    expect(await service.pendingBatch(), isNotNull);
    expect(_journalFile().existsSync(), isTrue);
    final reloaded = await WifiExportJournalStore().load();
    expect(reloaded, isNotNull);
    expect(reloaded!.items.single.payloadBytes, 160);
    expect(reloaded.items.single.committedBytes, 320);
    expect(reloaded.items.single.isCommitted, isFalse);

    await service.discardPendingBatch();
    expect(await _journalFile().exists(), isFalse);
    expect(await File(path).exists(), isTrue);
    expect(await File(path).length(), 320);
  });

  test('a same-length 320-byte commit against a 320-byte manifest is skipped',
      () async {
    const fileId = 1712000032;
    final path = _root.exportPath(fileId);
    final bytes = List<int>.generate(320, (i) => i & 0xFF);
    await _writeExport(fileId, bytes);
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: fileId,
          payloadBytes: 320,
          committedBytes: 320,
        ),
      ]),
    );

    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id, frames: 2);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 40)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 5));
    expect(saved, [path]);
    expect(device.connections, 0);
    expect(device.requestedFileIds, isEmpty);
    expect(await File(path).readAsBytes(), bytes);
    expect(await service.pendingBatch(), isNull);
  });

  test('zero-byte manifest entries are skipped without blocking the rest',
      () async {
    const zeroId = 1712000041;
    const smallId = 1712000043;
    const normalId = 1712000042;
    final normalPath = _root.exportPath(normalId);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final watch = Stopwatch()..start();
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [
            OfflineFileEntry(fileId: zeroId, sizeBytes: 0),
            OfflineFileEntry(fileId: smallId, sizeBytes: 10),
            OfflineFileEntry(fileId: normalId, sizeBytes: 20),
          ],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    watch.stop();

    expect(saved, [normalPath]);
    expect(device.requestedFileIds, [normalId]);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(File(_root.exportPath(zeroId)).existsSync(), isFalse);
    expect(File('${_root.exportPath(zeroId)}.part').existsSync(), isFalse);
    expect(File(_root.exportPath(smallId)).existsSync(), isFalse);
    expect(await service.pendingBatch(), isNull);
  });

  test('cancelling a resume keeps committed files and discard clears journal only',
      () async {
    const first = 1712000051;
    const second = 1712000052;
    final firstPath = _root.exportPath(first);
    final secondPath = _root.exportPath(second);
    final firstBytes = List<int>.generate(160, (i) => (i * 3) & 0xFF);
    await _writeExport(first, firstBytes);
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: first,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(fileId: second, payloadBytes: 160),
      ]),
    );

    final device = await _LoopbackDevice.start((session, fileId) async {
      if (fileId == second) return;
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final unrelatedPart = File(
      p.join(_root.exportsDir.path, '1712000599.opus.part'),
    );
    await unrelatedPart.parent.create(recursive: true);
    await unrelatedPart.writeAsBytes(List<int>.filled(9, 0x66), flush: true);

    final transfer = service.continuePendingBatchTo(
      device.endpoint,
      useSsl: false,
    );
    await _waitUntil(
      () => device.requestedFileIds.contains(second),
      reason: 'second file requested during resume',
    );
    await _waitUntil(
      () => File('$secondPath.part').existsSync(),
      reason: 'second .part exists before cancel',
    );
    await service.cancel();
    final saved = await transfer.timeout(const Duration(seconds: 6));

    expect(saved, [firstPath]);
    expect(await File(firstPath).readAsBytes(), firstBytes);
    expect(File(secondPath).existsSync(), isFalse);
    expect(File('$secondPath.part').existsSync(), isFalse);
    expect(_journalFile().existsSync(), isTrue);

    final pending = await service.pendingBatch();
    expect(pending, isNotNull);
    expect(pending!.remainingItems.map((i) => i.fileId), [second]);

    await service.discardPendingBatch();
    expect(_journalFile().existsSync(), isFalse);
    expect(await File(firstPath).readAsBytes(), firstBytes);
    expect(await unrelatedPart.exists(), isTrue);
    expect(await unrelatedPart.readAsBytes(), List<int>.filled(9, 0x66));
  });

  test('continuePendingBatch without an endpoint fails without requests',
      () async {
    const fileId = 1712000053;
    await _writePlan(
      _planWith(const [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)]),
    );
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    await expectLater(
      service.continuePendingBatch(),
      throwsA(
        isA<WifiExportFailure>().having(
          (failure) => failure.message,
          'message',
          softApTimeoutMessage,
        ),
      ),
    );
    expect(device.connections, 0);
    expect(_journalFile().existsSync(), isTrue);
  });

  test('cancelling during the seed write suppresses done and keeps journal',
      () async {
    const fileId = 1712000061;
    await _writeExport(fileId, List<int>.filled(160, 0x42));
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: fileId,
          payloadBytes: 160,
          committedBytes: 160,
        ),
      ]),
    );
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final store = _GatedJournalStore()
      ..writeEntered = Completer<void>()
      ..writeRelease = Completer<void>();
    final service = _service(journal: store);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
      useSsl: false,
    );
    await store.writeEntered!.future.timeout(const Duration(seconds: 3));
    await service.cancel();
    store.writeRelease!.complete();
    final saved = await transfer.timeout(const Duration(seconds: 6));
    await pumpEventQueue();

    expect(saved, isEmpty);
    expect(device.connections, 0);
    expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
    expect(events.where((e) => e.message.contains('已导出')), isEmpty);
    expect(store.clearCalls, 0);
    expect(await _journalFile().exists(), isTrue);
  });

  test('cancelling during the completion clear suppresses done and keeps saved',
      () async {
    const fileId = 1712000062;
    final path = _root.exportPath(fileId);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final store = _GatedJournalStore()
      ..clearEntered = Completer<void>()
      ..clearRelease = Completer<void>();
    final service = _service(journal: store);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
      useSsl: false,
    );
    await store.clearEntered!.future.timeout(const Duration(seconds: 5));
    await service.cancel();
    store.clearRelease!.complete();
    final saved = await transfer.timeout(const Duration(seconds: 6));
    await pumpEventQueue();

    expect(saved, [path]);
    expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
    expect(await _journalFile().exists(), isFalse);
    final probe = _service();
    addTearDown(probe.dispose);
    expect(await probe.pendingBatch(), isNull);
  });

  test('failed completion clear leaves the all-complete journal for self-heal',
      () async {
    const fileId = 1712000063;
    final path = _root.exportPath(fileId);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final store = _GatedJournalStore()..throwOnClear = true;
    final service = _service(journal: store);
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 5));
    expect(saved, [path]);
    expect(service.current.phase, ExportPhase.done);
    expect(await _journalFile().exists(), isTrue);

    final probe = _service();
    addTearDown(probe.dispose);
    expect(await probe.pendingBatch(), isNull);
    expect(await _journalFile().exists(), isFalse);
  });

  test('hanging completion clear times out and leaves journal for self-heal',
      () async {
    const fileId = 1712000064;
    final path = _root.exportPath(fileId);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final store = _GatedJournalStore()
      ..hangClearCompleter = Completer<void>();
    addTearDown(() {
      final hang = store.hangClearCompleter;
      if (hang != null && !hang.isCompleted) hang.complete();
    });
    final service = _service(journal: store);
    addTearDown(service.dispose);

    final watch = Stopwatch()..start();
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 6));
    watch.stop();
    expect(saved, [path]);
    expect(service.current.phase, ExportPhase.done);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(await _journalFile().exists(), isTrue);

    final probe = _service();
    addTearDown(probe.dispose);
    expect(await probe.pendingBatch(), isNull);
    expect(await _journalFile().exists(), isFalse);
  });

  test('cancelling the all-complete short-circuit during clear returns paths',
      () async {
    const fileId = 1712000065;
    final path = _root.exportPath(fileId);
    await _writeExport(fileId, List<int>.filled(160, 0x24));
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: fileId,
          payloadBytes: 160,
          committedBytes: 160,
        ),
      ]),
    );
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final store = _GatedJournalStore()
      ..clearEntered = Completer<void>()
      ..clearRelease = Completer<void>();
    final service = _service(journal: store);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
      useSsl: false,
    );
    await store.clearEntered!.future.timeout(const Duration(seconds: 3));
    await service.cancel();
    store.clearRelease!.complete();
    final saved = await transfer.timeout(const Duration(seconds: 6));
    await pumpEventQueue();

    expect(saved, [path]);
    expect(device.connections, 0);
    expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
    expect(await _journalFile().exists(), isFalse);
    final probe = _service();
    addTearDown(probe.dispose);
    expect(await probe.pendingBatch(), isNull);
  });

  test('a .part write failure during resume fails bounded and keeps journal',
      () async {
    const first = 1712000071;
    const second = 1712000072;
    final firstPath = _root.exportPath(first);
    final secondPath = _root.exportPath(second);
    final firstBytes = List<int>.generate(160, (i) => 0x40 + (i % 32));
    await _writeExport(first, firstBytes);
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: first,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(fileId: second, payloadBytes: 160),
      ]),
    );
    final partDirectory = Directory('$secondPath.part');
    await partDirectory.create(recursive: true);
    addTearDown(() => _deleteRecursively(partDirectory.path));

    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final watch = Stopwatch()..start();
    final outcome = await _outcomeOf(
      service.continuePendingBatchTo(device.endpoint, useSsl: false),
      const Duration(seconds: 8),
    );
    watch.stop();

    expect(outcome, isNot(same(_stillRunning)));
    expect(outcome, isA<WifiExportFailure>());
    expect(outcome, isNot(isA<List<String>>()));
    expect(wifiExportErrorText(outcome), wifiExportGenericText);
    expect(service.current.phase, ExportPhase.error);
    expect(service.current.error, wifiExportGenericText);
    expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
    expect(await File(firstPath).readAsBytes(), firstBytes);
    expect(await partDirectory.exists(), isTrue);
    expect(File(secondPath).existsSync(), isFalse);

    final reloaded = await WifiExportJournalStore().load();
    expect(reloaded, isNotNull);
    expect(reloaded!.items[0].isCommitted, isTrue);
    expect(reloaded.items[1].isCommitted, isFalse);
    expect(reloaded.items[1].committedBytes, isNull);
  });

  test('seed fails closed before any request when journal path is a directory',
      () async {
    final journalDirectory = Directory(_journalFile().path);
    await journalDirectory.create(recursive: true);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: 1712000081, sizeBytes: 20)],
        useSsl: false,
      ),
      const Duration(seconds: 5),
    );

    expect(outcome, isA<WifiExportFailure>());
    expect(wifiExportErrorText(outcome), wifiExportGenericText);
    expect(service.current.phase, ExportPhase.error);
    expect(service.current.error, wifiExportGenericText);
    expect(device.connections, 0);
    expect(await journalDirectory.exists(), isTrue);
    final leftovers = journalDirectory.parent
        .listSync()
        .whereType<File>()
        .where(
          (file) =>
              p.basename(file.path).startsWith(
                '${WifiExportJournalStore.fileName}.',
              ) &&
              file.path.endsWith('.tmp'),
        );
    expect(leftovers, isEmpty);
  });

  test('seed fails closed when journal load throws', () async {
    final store = _ThrowingJournalStore(
      loadError: StateError('journal read failed'),
    );
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service(journal: store);
    addTearDown(service.dispose);

    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: 1712000082, sizeBytes: 20)],
        useSsl: false,
      ),
      const Duration(seconds: 3),
    );

    expect(outcome, isA<WifiExportFailure>());
    expect(service.current.error, wifiExportGenericText);
    expect(device.connections, 0);
    expect(store.loadCalls, greaterThanOrEqualTo(1));
    expect(store.writeCalls, 0);
  });

  test('seed fails bounded when journal load never completes', () async {
    final store = _HangingLoadStore();
    addTearDown(store.release);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service(journal: store);
    addTearDown(service.dispose);

    final watch = Stopwatch()..start();
    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: 1712000083, sizeBytes: 20)],
        useSsl: false,
      ),
      const Duration(seconds: 5),
    );
    watch.stop();

    expect(outcome, isA<WifiExportFailure>());
    expect(service.current.error, wifiExportGenericText);
    expect(device.connections, 0);
    expect(
      watch.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
  });

  test('seed fails bounded when journal write never completes', () async {
    final store = _HangingWriteStore();
    addTearDown(store.release);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service(journal: store);
    addTearDown(service.dispose);

    final watch = Stopwatch()..start();
    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: 1712000084, sizeBytes: 20)],
        useSsl: false,
      ),
      const Duration(seconds: 5),
    );
    watch.stop();

    expect(outcome, isA<WifiExportFailure>());
    expect(service.current.error, wifiExportGenericText);
    expect(device.connections, 0);
    expect(
      watch.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
  });

  test('pendingBatch never throws and keeps the journal on load failures',
      () async {
    final throwing = _ThrowingJournalStore(
      loadError: StateError('journal read failed'),
    );
    final serviceThrowing = _service(journal: throwing);
    addTearDown(serviceThrowing.dispose);
    expect(await serviceThrowing.pendingBatch(), isNull);
    expect(throwing.clearCalls, 0);
    expect(throwing.writeCalls, 0);

    final hanging = _HangingLoadStore();
    addTearDown(hanging.release);
    final serviceHanging = _service(journal: hanging);
    addTearDown(serviceHanging.dispose);
    final watch = Stopwatch()..start();
    final result = await serviceHanging
        .pendingBatch()
        .timeout(const Duration(seconds: 5));
    watch.stop();
    expect(result, isNull);
    expect(hanging.clearCalls, 0);
    expect(hanging.writeCalls, 0);
    expect(
      watch.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
  });

  test('same hanging journal fails closed during seed and returns null on query',
      () async {
    final store = _HangingLoadStore();
    addTearDown(store.release);
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);
    final service = _service(journal: store);
    addTearDown(service.dispose);

    expect(
      await service.pendingBatch().timeout(const Duration(seconds: 5)),
      isNull,
    );
    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: 1712000085, sizeBytes: 20)],
        useSsl: false,
      ),
      const Duration(seconds: 5),
    );
    expect(outcome, isA<WifiExportFailure>());
    expect(service.current.error, wifiExportGenericText);
    expect(device.connections, 0);
    expect(store.writeCalls, 0);
    expect(store.clearCalls, 0);
  });

  test('commit record is written before rename and its failure keeps seed state',
      () async {
    const fileId = 1712000091;
    final exportPath = _root.exportPath(fileId);
    final partPath = '$exportPath.part';
    final device = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(device.close);

    var sawPartBeforeRename = false;
    var sawOpusBeforeRename = false;
    final successStore = _ProbeJournalStore();
    successStore.onWrite = (call, plan) {
      if (call == 2) {
        sawPartBeforeRename = File(partPath).existsSync();
        sawOpusBeforeRename = File(exportPath).existsSync();
        expect(plan.items.single.committedBytes, 160);
      }
    };
    final service = _service(journal: successStore);
    addTearDown(service.dispose);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 5));

    expect(saved, [exportPath]);
    expect(successStore.writeCalls, 2);
    expect(sawPartBeforeRename, isTrue);
    expect(sawOpusBeforeRename, isFalse);
    expect(await File(exportPath).length(), 160);
    expect(await File(partPath).exists(), isFalse);
    expect(successStore.clearCalls, 1);
    expect(successStore.stored, isNull);

    const failingId = 1712000092;
    final failingPath = _root.exportPath(failingId);
    final failingPart = '$failingPath.part';
    final failingStore = _ProbeJournalStore()..failWriteAt = 2;
    var failingObservedPart = false;
    var failingObservedOpus = false;
    failingStore.onWrite = (call, plan) {
      if (call == 2) {
        failingObservedPart = File(failingPart).existsSync();
        failingObservedOpus = File(failingPath).existsSync();
      }
    };
    final failingService = _service(journal: failingStore);
    addTearDown(failingService.dispose);
    final failingDevice = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(failingDevice.close);

    final outcome = await _outcomeOf(
      failingService.transferFiles(
        endpoint: failingDevice.endpoint,
        files: [OfflineFileEntry(fileId: failingId, sizeBytes: 20)],
        useSsl: false,
      ),
      const Duration(seconds: 5),
    );

    expect(outcome, isNot(same(_stillRunning)));
    expect(outcome, isNot(isA<List<String>>()));
    expect(failingObservedPart, isTrue);
    expect(failingObservedOpus, isFalse);
    expect(failingService.current.phase, ExportPhase.error);
    expect(failingService.current.error, wifiExportGenericText);
    expect(await File(failingPath).exists(), isFalse);
    expect(await File(failingPart).exists(), isFalse);
    expect(failingStore.writeCalls, 2);
    expect(failingStore.clearCalls, 0);
    expect(failingStore.stored, isNotNull);
    expect(failingStore.stored!.items.single.committedBytes, isNull);
  });

  test('a new selection replaces the old plan and keeps old exports intact',
      () async {
    const oldCommitted = 1712000101;
    const oldPending = 1712000102;
    const fresh = 1712000103;
    final oldPath = _root.exportPath(oldCommitted);
    final oldBytes = List<int>.filled(160, 0x6b);
    await _writeExport(oldCommitted, oldBytes);
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: oldCommitted,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(fileId: oldPending, payloadBytes: 160),
      ]),
    );

    final holdDevice = await _LoopbackDevice.start((session, fileId) async {
      if (fileId == fresh) return;
    });
    addTearDown(holdDevice.close);
    final service = _service();
    addTearDown(service.dispose);
    final transfer = service.transferFiles(
      endpoint: holdDevice.endpoint,
      files: [OfflineFileEntry(fileId: fresh, sizeBytes: 20)],
      useSsl: false,
    );
    await _waitUntil(
      () => holdDevice.requestedFileIds.contains(fresh),
      reason: 'new selection requested',
    );
    final replaced = await WifiExportJournalStore().load();
    expect(replaced, isNotNull);
    expect(replaced!.items.map((i) => i.fileId).toList(), [fresh]);
    expect(replaced.items.single.committedBytes, isNull);
    expect(await File(oldPath).readAsBytes(), oldBytes);
    expect(File(_root.exportPath(oldPending)).existsSync(), isFalse);
    await service.cancel();
    await transfer.timeout(const Duration(seconds: 6));

    const retryCommitted = 1712000104;
    const retryPending = 1712000105;
    final retryCommittedPath = _root.exportPath(retryCommitted);
    final retryPendingPath = _root.exportPath(retryPending);
    final retryBytes = List<int>.filled(160, 0x3c);
    await _writeExport(retryCommitted, retryBytes);
    await _writePlan(
      _planWith(const [
        WifiExportPlanItem(
          fileId: retryCommitted,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        WifiExportPlanItem(fileId: retryPending, payloadBytes: 160),
      ]),
    );
    final retryDevice = await _LoopbackDevice.start((session, id) async {
      await _serveFile(session, id);
    });
    addTearDown(retryDevice.close);
    final retryService = _service();
    addTearDown(retryService.dispose);
    final retried = await retryService
        .transferFiles(
          endpoint: retryDevice.endpoint,
          files: [
            OfflineFileEntry(fileId: retryCommitted, sizeBytes: 20),
            OfflineFileEntry(fileId: retryPending, sizeBytes: 20),
          ],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(retryDevice.requestedFileIds, [retryPending]);
    expect(retried, [retryCommittedPath, retryPendingPath]);
    expect(await File(retryCommittedPath).readAsBytes(), retryBytes);
    expect(await retryService.pendingBatch(), isNull);
  });
}
