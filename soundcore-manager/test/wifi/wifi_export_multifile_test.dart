// Multi-file Wi-Fi export regression tests.
//
// The device's 1A/0A done frame carries no file id. A late done for file N
// must not complete file N+1's completer before any of its data arrives.
// These tests use a loopback WebSocket device and no real SoftAP.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_wifi_multifile_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() {
    HttpOverrides.global = null;
  });

  test('a late 1A0A from file 1 does not abort file 2', () async {
    const first = 1700000301;
    const second = 1700000302;
    final device = await _MultiFileDevice.start(
      firstFileId: first,
      secondFileId: second,
      firstDoneOnSecondRequest: false,
      firstDoneDelay: const Duration(milliseconds: 300),
      secondDataDelay: const Duration(milliseconds: 700),
    );
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
      fileDoneGrace: const Duration(milliseconds: 500),
    );
    addTearDown(service.dispose);

    final saved = await service.transferFiles(
      endpoint: device.endpoint,
      files: [
        OfflineFileEntry(fileId: first, sizeBytes: 20),
        OfflineFileEntry(fileId: second, sizeBytes: 20),
      ],
      useSsl: false,
    );

    expect(saved, hasLength(2));
    expect(await File(saved[0]).length(), 160);
    expect(await File(saved[1]).length(), 160);
    addTearDown(() async {
      for (final path in saved) {
        await _deleteIfExists(path);
      }
    });
  });

  test('a 1A0A before file 2 has any data is treated as stale', () async {
    const first = 1700000303;
    const second = 1700000304;
    final device = await _MultiFileDevice.start(
      firstFileId: first,
      secondFileId: second,
      firstDoneOnSecondRequest: true,
      firstDoneDelay: const Duration(milliseconds: 50),
      secondDataDelay: const Duration(milliseconds: 300),
    );
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
      fileDoneGrace: const Duration(milliseconds: 200),
    );
    addTearDown(service.dispose);

    final saved = await service.transferFiles(
      endpoint: device.endpoint,
      files: [
        OfflineFileEntry(fileId: first, sizeBytes: 20),
        OfflineFileEntry(fileId: second, sizeBytes: 20),
      ],
      useSsl: false,
    );

    expect(saved, hasLength(2));
    expect(await File(saved[0]).length(), 160);
    expect(await File(saved[1]).length(), 160);
    addTearDown(() async {
      for (final path in saved) {
        await _deleteIfExists(path);
      }
    });
  });

  // The device's 1A/0A has no file id, so a cancel that lands between "all
  // slices received" and "1A/0A arrived" used to be indistinguishable from a
  // device done: cancel() completes `_fileDone` as a wake-up, and the publish
  // path then flushed, verified and renamed the cancelled `.part`. These tests
  // pin the commit contract: the `.opus` appears only from an attempt that was
  // not cancelled before `rename`, and a previously committed export is never
  // overwritten or deleted by a cancelled retry.
  group('Wi-Fi export cancel/publish race', () {
    test('cancel after the byte count and before 1A0A leaves no .opus',
        () async {
      const fileId = 1700000401;
      final exportPath = await appTestExportPath(fileId);
      final partPath = '$exportPath.part';
      addTearDown(() async {
        await _deleteIfExists(exportPath);
        await _deleteIfExists(partPath);
      });

      // Head + one 160 B slice, then never 1A/0A.
      final device = await _ScriptedDevice.start([
        const _DeviceFileScript(fileId: fileId),
      ]);
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        // Long enough that the cancelled attempt would still be sitting in the
        // done-grace wait if the cancel were treated as a device done.
        fileDoneGrace: const Duration(seconds: 3),
      );
      addTearDown(service.dispose);

      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final graceBase = service.deviceDoneGraceWaits;
      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      );
      // Observe the result later; this only prevents an unhandled-error window
      // if the transfer fails before the assertions below.
      transfer.ignore();

      await _waitForProgress(
        service,
        (p) => p.currentFileId == fileId && p.bytesReceived >= 160,
        label: 'file $fileId to report its complete 160 B',
      );
      // Cancel inside the device-done grace wait: the bytes are validated and
      // the device has not sent 1A/0A yet. Polling the service's entry counter
      // is deterministic; a fixed sleep would race the 120 ms completion poll.
      await _waitForGrace(
        service,
        baseline: graceBase,
        label: 'file $fileId to enter the done-grace wait',
      );

      final stopwatch = Stopwatch()..start();
      await service.cancel();
      final saved = await transfer.timeout(const Duration(seconds: 6));
      stopwatch.stop();
      await _settleProgress();

      expect(saved, isEmpty, reason: 'a cancelled transfer saves nothing');
      expect(
        await File(exportPath).exists(),
        isFalse,
        reason: 'a cancelled attempt must not publish <id>.opus',
      );
      expect(
        await File(partPath).exists(),
        isFalse,
        reason: 'the cancelled attempt must remove only its own .part',
      );
      expect(service.current.phase, ExportPhase.idle);
      expect(service.current.error, isNull);
      expect(
        events.where((e) => e.phase == ExportPhase.done),
        isEmpty,
        reason: 'cancel must never emit a done phase',
      );
      expect(
        events.where((e) => e.savedPaths.contains(exportPath)),
        isEmpty,
        reason: 'cancel must never announce the cancelled file as saved',
      );
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason: 'cancel must not wait out the 3 s done-grace window',
      );
    });

    test('cancel must not overwrite a previously committed .opus', () async {
      const fileId = 1700000402;
      final exportPath = await appTestExportPath(fileId);
      final partPath = '$exportPath.part';
      addTearDown(() async {
        await _deleteIfExists(exportPath);
        await _deleteIfExists(partPath);
      });

      // A previous, complete export with known content.
      final existing = File(exportPath);
      await existing.parent.create(recursive: true);
      await existing.writeAsBytes(List<int>.filled(160, 0x7f), flush: true);

      final device = await _ScriptedDevice.start([
        const _DeviceFileScript(fileId: fileId),
      ]);
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        fileDoneGrace: const Duration(seconds: 3),
      );
      addTearDown(service.dispose);

      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      );
      transfer.ignore();

      await _waitForProgress(
        service,
        (p) => p.currentFileId == fileId && p.bytesReceived >= 160,
        label: 'file $fileId to report its complete 160 B',
      );

      await service.cancel();
      final saved = await transfer.timeout(const Duration(seconds: 6));
      await _settleProgress();

      final bytes = await File(exportPath).readAsBytes();
      expect(bytes, hasLength(160));
      expect(
        bytes.every((b) => b == 0x7f),
        isTrue,
        reason: 'the cancelled retry must leave the committed bytes untouched',
      );
      expect(await File(partPath).exists(), isFalse);
      expect(saved, isEmpty);
      expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
    });

    test('multi-file cancel during file 2 done-wait keeps file 1', () async {
      const first = 1700000403;
      const second = 1700000404;
      final firstPath = await appTestExportPath(first);
      final secondPath = await appTestExportPath(second);
      addTearDown(() async {
        await _deleteIfExists(firstPath);
        await _deleteIfExists('$firstPath.part');
        await _deleteIfExists(secondPath);
        await _deleteIfExists('$secondPath.part');
      });

      final device = await _ScriptedDevice.start([
        // File 1 completes normally (head + slice + 1A0A shortly after).
        _DeviceFileScript(
          fileId: first,
          doneDelay: const Duration(milliseconds: 50),
        ),
        // File 2 sends every byte but never 1A0A.
        const _DeviceFileScript(fileId: second),
      ]);
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        fileDoneGrace: const Duration(seconds: 3),
      );
      addTearDown(service.dispose);

      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [
          OfflineFileEntry(fileId: first, sizeBytes: 20),
          OfflineFileEntry(fileId: second, sizeBytes: 20),
        ],
        useSsl: false,
      );
      transfer.ignore();

      await _waitForProgress(
        service,
        (p) => p.currentFileId == second && p.bytesReceived >= 160,
        label: 'file $second to report its complete 160 B',
      );

      final stopwatch = Stopwatch()..start();
      await service.cancel();
      final saved = await transfer.timeout(const Duration(seconds: 6));
      stopwatch.stop();
      await _settleProgress();

      expect(saved, [firstPath]);
      expect(await File(firstPath).length(), 160);
      // The scripted device's slice payload is deterministic; the committed
      // first file must be byte-identical, not merely the right length.
      expect(
        await File(firstPath).readAsBytes(),
        [0xbc, ...List<int>.filled(159, 1)],
        reason: 'the committed first file must be the exact device payload',
      );
      expect(
        await File('$firstPath.part').exists(),
        isFalse,
        reason: 'the committed first file must not leave a .part behind',
      );
      expect(
        await File(secondPath).exists(),
        isFalse,
        reason: 'the cancelled second file must not be published',
      );
      expect(await File('$secondPath.part').exists(), isFalse);
      expect(
        events.where((e) => e.savedPaths.contains(secondPath)),
        isEmpty,
      );
      expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason: 'cancel must not wait out the 3 s done-grace window',
      );
    });

    test('cancel before the byte count is complete leaves no .opus and no .part',
        () async {
      const fileId = 1700000405;
      final exportPath = await appTestExportPath(fileId);
      final partPath = '$exportPath.part';
      addTearDown(() async {
        await _deleteIfExists(exportPath);
        await _deleteIfExists(partPath);
      });

      final device = await _ScriptedDevice.start([
        const _DeviceFileScript(fileId: fileId),
      ]);
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        fileDoneGrace: const Duration(seconds: 3),
      );
      addTearDown(service.dispose);

      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      // Manifest wants two frames (320 B); the device only ever sends one.
      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 40)],
        useSsl: false,
      );
      transfer.ignore();

      await _waitForProgress(
        service,
        (p) => p.currentFileId == fileId && p.bytesReceived >= 160,
        label: 'file $fileId to report its first 160 B',
      );

      await service.cancel();
      final saved = await transfer.timeout(const Duration(seconds: 6));
      await _settleProgress();

      expect(saved, isEmpty);
      expect(await File(exportPath).exists(), isFalse);
      expect(await File(partPath).exists(), isFalse);
      expect(service.current.phase, ExportPhase.idle);
      expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
      expect(events.where((e) => e.savedPaths.contains(exportPath)), isEmpty);
    });

    test('no 1A0A and no cancel still publishes at the exact byte count',
        () async {
      const fileId = 1700000406;
      final exportPath = await appTestExportPath(fileId);
      final partPath = '$exportPath.part';
      addTearDown(() async {
        await _deleteIfExists(exportPath);
        await _deleteIfExists(partPath);
      });

      final device = await _ScriptedDevice.start([
        const _DeviceFileScript(fileId: fileId),
      ]);
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        // A short grace keeps an uncancelled, done-less file from adding 3 s.
        fileDoneGrace: const Duration(milliseconds: 150),
      );
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 10));

      expect(saved, [exportPath]);
      expect(await File(exportPath).length(), 160);
      expect(await File(partPath).exists(), isFalse);
    });

    test('cancel after commit keeps the committed file', () async {
      const fileId = 1700000407;
      final exportPath = await appTestExportPath(fileId);
      final partPath = '$exportPath.part';
      addTearDown(() async {
        await _deleteIfExists(exportPath);
        await _deleteIfExists(partPath);
      });

      final device = await _ScriptedDevice.start([
        _DeviceFileScript(
          fileId: fileId,
          doneDelay: const Duration(milliseconds: 10),
        ),
      ]);
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        fileDoneGrace: const Duration(milliseconds: 500),
      );
      addTearDown(service.dispose);

      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 10));

      expect(saved, [exportPath]);
      expect(await File(exportPath).length(), 160);

      await service.cancel();
      await _settleProgress();

      expect(
        await File(exportPath).exists(),
        isTrue,
        reason: 'a commit that already happened is never rolled back',
      );
      expect(await File(exportPath).length(), 160);
      expect(await File(partPath).exists(), isFalse);
    });
  });
}

/// Script for one file the loopback device serves when it is requested.
///
/// The head announces one 160 B frame and exactly one slice is sent; a file
/// whose manifest wants more frames (see the short-transfer test) simply never
/// receives the rest.
class _DeviceFileScript {
  const _DeviceFileScript({
    required this.fileId,
    this.doneDelay,
  });

  final int fileId;

  /// Delay before the 1A/0A; null means the device never sends one.
  final Duration? doneDelay;
}

/// Loopback WebSocket device: head + N slices + optional 1A/0A per request.
class _ScriptedDevice {
  _ScriptedDevice(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;

  static Future<_ScriptedDevice> start(List<_DeviceFileScript> files) async {
    final byId = {for (final f in files) f.fileId: f};
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = _ScriptedDevice(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(request);
      final responded = <int>{};
      ws.listen((message) {
        if (message is! String) return;
        final fileId = _requestFileId(message);
        final script = byId[fileId];
        // One scripted response per file: a duplicate request must not replay
        // slices into a later attempt.
        if (script == null || !responded.add(fileId!)) return;
        if (ws.readyState != WebSocket.open) return;
        ws.add(_rxFrame(
          0x1A,
          0x07,
          _shortHeadPayload(script.fileId, 166),
        ));
        ws.add(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
        final doneDelay = script.doneDelay;
        if (doneDelay != null) {
          Timer(doneDelay, () {
            if (ws.readyState == WebSocket.open) {
              ws.add(_rxFrame(0x1A, 0x0A, const []));
            }
          });
        }
      });
    });
    return device;
  }

  Future<void> close() => _server.close(force: true);
}

/// Polls [service.current] until [predicate] holds, with a bounded deadline.
///
/// Progress events are the deterministic trigger for the cancel race: the
/// device's byte count is observable before the done-grace window ends, so the
/// test never has to guess with a fixed sleep.
Future<void> _waitForProgress(
  WifiExportService service,
  bool Function(ExportProgress progress) predicate, {
  required String label,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final stopwatch = Stopwatch()..start();
  while (!predicate(service.current)) {
    if (stopwatch.elapsed > timeout) {
      throw TestFailure(
        'timed out after ${timeout.inMilliseconds} ms waiting for $label; '
        'current: ${_describeProgress(service.current)}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Polls the service's done-grace entry counter instead of sleeping a fixed
/// interval. This places the cancel after bytes are verified and before any
/// device 1A/0A can arrive, which is the window the commit contract protects.
Future<void> _waitForGrace(
  WifiExportService service, {
  required int baseline,
  required String label,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final stopwatch = Stopwatch()..start();
  while (service.deviceDoneGraceWaits <= baseline) {
    if (stopwatch.elapsed > timeout) {
      throw TestFailure(
        'timed out after ${timeout.inMilliseconds} ms waiting for $label; '
        'graceWaits=${service.deviceDoneGraceWaits}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

String _describeProgress(ExportProgress p) =>
    'phase=${p.phase} file=${p.currentFileId} '
    'received=${p.bytesReceived}/${p.bytesExpected} '
    'message="${p.message}" error=${p.error}';

/// Lets broadcast progress events queued right before a future completed be
/// delivered before assertions inspect the collected list.
Future<void> _settleProgress() => Future<void>.delayed(Duration.zero);

class _MultiFileDevice {
  _MultiFileDevice(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;

  static Future<_MultiFileDevice> start({
    required int firstFileId,
    required int secondFileId,
    required bool firstDoneOnSecondRequest,
    required Duration firstDoneDelay,
    required Duration secondDataDelay,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = _MultiFileDevice(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(request);
      var firstSent = false;
      var secondSent = false;
      var firstDoneScheduled = false;

      void sendDone(int fileId) {
        if (ws.readyState == WebSocket.open) {
          ws.add(_rxFrame(0x1A, 0x0A, const []));
        }
      }

      void scheduleFirstDone() {
        if (firstDoneScheduled) return;
        firstDoneScheduled = true;
        Timer(firstDoneDelay, () => sendDone(firstFileId));
      }

      ws.listen((message) {
        if (message is! String) return;
        final fileId = _requestFileId(message);
        if (fileId == firstFileId && !firstSent) {
          firstSent = true;
          ws.add(_rxFrame(0x1A, 0x07, _shortHeadPayload(firstFileId, 166)));
          ws.add(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
          if (!firstDoneOnSecondRequest) scheduleFirstDone();
          return;
        }
        if (fileId == secondFileId && !secondSent) {
          secondSent = true;
          if (firstDoneOnSecondRequest) scheduleFirstDone();
          Timer(secondDataDelay, () {
            if (ws.readyState != WebSocket.open) return;
            ws.add(_rxFrame(0x1A, 0x07, _shortHeadPayload(secondFileId, 166)));
            ws.add(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
            ws.add(_rxFrame(0x1A, 0x0A, const []));
          });
        }
      });
    });
    return device;
  }

  Future<void> close() => _server.close(force: true);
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

Future<void> _deleteIfExists(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } catch (_) {}
}
