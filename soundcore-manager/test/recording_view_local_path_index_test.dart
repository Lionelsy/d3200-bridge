// C2: a fileId-only `recordingView` must resolve from `localPathsByFileId`
// alone. The map is the authoritative {fileId: path} projection of
// `exportedPaths` (both are rebuilt together by the controller's register/
// replace helpers), so a miss means "no local copy" and must never trigger a
// scan of the whole catalog.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late Directory exportsDir;
  late RecorderController controller;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('c2_local_index_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    exportsDir = Directory(p.join(directory.path, 'AnkerRecorder', 'exports'));
    controller = RecorderController(loadPersistedState: false);
  });

  tearDown(() async {
    controller.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  /// The invariant this file exists to protect: the map is exactly the
  /// `{fileId: path}` projection of the catalog, using the same parser the
  /// controller uses when it rebuilds the index.
  void expectIndex(RecorderController c) {
    final expected = <int, String>{};
    for (final path in c.exportedPaths) {
      final id = ExportCatalog.fileIdFromPath(path);
      if (id != null) expected[id] = path;
    }
    expect(
      c.localPathsByFileId.length,
      expected.length,
      reason: 'index size must match the catalog projection',
    );
    expect(
      c.localPathsByFileId,
      expected,
      reason: 'index must be the {fileId: path} projection of exportedPaths',
    );
  }

  Future<File> writeWav(String name) async {
    await exportsDir.create(recursive: true);
    return File(p.join(exportsDir.path, name))..writeAsBytesSync([1, 2, 3, 4]);
  }

  test('refreshLocalFiles registers the export in the fileId index', () async {
    final file = await writeWav('128.wav');

    await controller.refreshLocalFiles();

    expect(controller.exportedPaths, [file.path]);
    expect(controller.localPathFor(128), file.path);
    expect(
      controller.recordingView(const RecordingReference(fileId: 128)).path,
      file.path,
      reason: 'a fileId-only view resolves through the index',
    );
    expectIndex(controller);
  });

  test('renameLocalExport keeps catalog, index and view in sync', () async {
    final file = await writeWav('128.wav');
    await controller.refreshLocalFiles();

    final newPath = await controller.renameLocalExport(file.path, 'Renamed');

    expect(newPath, p.join(exportsDir.path, '128_Renamed.wav'));
    expect(File(newPath).existsSync(), isTrue);
    expect(controller.exportedPaths, [newPath]);
    expect(controller.localPathFor(128), newPath);
    expect(
      controller.recordingView(const RecordingReference(fileId: 128)).path,
      newPath,
    );
    expectIndex(controller);
  });

  test(
    'deleteLocalExports clears catalog, index and fileId-only view',
    () async {
      final file = await writeWav('128.wav');
      await controller.refreshLocalFiles();

      final outcome = await controller.deleteLocalExports([file.path]);

      expect(outcome.deleted, 1);
      expect(controller.exportedPaths, isEmpty);
      expect(controller.localPathsByFileId, isEmpty);
      expect(
        controller.recordingView(const RecordingReference(fileId: 128)).path,
        isNull,
        reason: 'a deleted export must not resolve to a local copy',
      );
      expectIndex(controller);
    },
  );

  test('empty and missing export directories clear both sides', () async {
    await exportsDir.create(recursive: true);
    await controller.refreshLocalFiles();
    expect(controller.exportedPaths, isEmpty);
    expect(controller.localPathsByFileId, isEmpty);
    expectIndex(controller);

    final file = await writeWav('128.wav');
    await controller.refreshLocalFiles();
    expect(controller.localPathFor(128), file.path);

    await exportsDir.delete(recursive: true);
    await controller.refreshLocalFiles();
    expect(controller.exportedPaths, isEmpty);
    expect(controller.localPathsByFileId, isEmpty);
    expect(
      controller.recordingView(const RecordingReference(fileId: 128)).path,
      isNull,
    );
    expectIndex(controller);
  });

  test(
    'the first realtime path registers into both catalog and index',
    () async {
      final path = p.join(directory.path, '300.opus');

      controller.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: 300,
          path: path,
          bytesReceived: 160,
        ),
      );

      expect(controller.exportedPaths, [path]);
      expect(controller.localPathFor(300), path);
      expect(
        controller.recordingView(const RecordingReference(fileId: 300)).path,
        path,
      );
      expectIndex(controller);
    },
  );

  test('a fileId-only view never scans exportedPaths', () {
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = ['/tmp/128.wav'];
    addTearDown(c.dispose);

    // Test-only inconsistent state: production only writes the catalog through
    // the helpers that rebuild the index. The removed linear fallback would
    // return /tmp/128.wav here; the index says there is no local copy.
    expect(
      c.recordingView(const RecordingReference(fileId: 128)).path,
      isNull,
      reason: 'the catalog must not be scanned when the index misses',
    );
    // The reference's own path still wins, so live/session rows keep a path.
    expect(
      c
          .recordingView(
            const RecordingReference(fileId: 128, path: '/tmp/explicit.wav'),
          )
          .path,
      '/tmp/explicit.wav',
      reason: '`path ??= session?.path ?? ref.path` must stay in place',
    );
  });

  test(
    'a session path backs a fileId-only view when the index misses',
    () async {
      final ble = _StartedBle();
      final c = RecorderController(loadPersistedState: false, ble: ble);
      addTearDown(c.dispose);
      c.connected = false;
      final path = p.join(directory.path, '200.opus');

      ble.emitRecordStarted(200);
      await Future<void>.delayed(Duration.zero);
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: 200,
          path: path,
          // Zero bytes: the state must not register the path in the catalog, so
          // the view can only get a path from the session fallback.
          bytesReceived: 0,
        ),
      );

      expect(c.exportedPaths, isEmpty);
      expect(c.localPathsByFileId, isEmpty);
      expect(
        c.recordingView(const RecordingReference(fileId: 200)).path,
        path,
        reason: 'a live session path must not depend on the local index',
      );
    },
  );
}

/// Minimal fake that only announces a device-key recording start (1A/06).
class _StartedBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();

  void emitRecordStarted(int fileId) => _packets.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: 0x1A,
      cmdId: 0x06,
      payload: (ByteData(
        4,
      )..setUint32(0, fileId, Endian.little)).buffer.asUint8List(),
    ),
  );

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() => _packets.close();
}
