// Interleaving probes around the shared publish entry and its controller hook.
//
// When a verified download publishes `<id>.opus` over a different-content old
// export, the old bytes move to `.quarantine/` together with the transcript
// state that belongs to them. That ownership transfer must also work when the
// startup transcript load is still in flight: the transcript saved on disk for
// the old path belongs with the preserved bytes, wherever they went.
//
// Everything here is offline and deterministic: a scripted in-memory BLE wire,
// an isolated temporary root, and the transcript store's load gate to hold the
// startup merge open while the download publishes.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;
int _idSeq = 0;

int _nextId() => 1796000000 + (++_idSeq) * 100;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('export_publish_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await _drainTranscriptWrites();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    try {
      if (await _root.settingsFile.exists()) await _root.settingsFile.delete();
    } catch (_) {}
    for (final path in <String>[
      _root.exportsDir.path,
      _root.transcriptsFile.path,
      '${_root.transcriptsFile.path}.tmp',
    ]) {
      _deleteIfExists(path);
    }
  });

  tearDown(() async {
    TranscriptStore.debugLoadGate = null;
    _deleteIfExists(_root.exportsDir.path);
  });

  test(
    'a collision publish while the transcript load is pending keeps the old '
    'transcript on the preserved copy',
    () async {
      final id = _nextId();
      final oldPath = await _writeExport(id, bytes: List<int>.filled(320, 0x55));
      final oldBytes = File(oldPath).readAsBytesSync();
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: <String, String>{oldPath: 'old recording transcript'},
          byFileId: <int, String>{id: 'old recording transcript'},
          aliasesByPath: const <String, Map<String, String>>{},
          aliasesByFileId: const <int, Map<String, String>>{},
        ),
      );

      // Hold the startup transcript merge open across the publish.
      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });

      final ble = _ScriptedBle()..responseFrames = 1;
      addTearDown(ble.dispose);
      final c = _controller(ble);
      await _until(() => c.settingsReady, reason: 'settings loaded');
      await _until(() => c.localLibraryLoaded, reason: 'local exports loaded');
      expect(c.exportedPaths, <String>[oldPath]);
      expect(
        c.transcriptsReady,
        isA<Future<void>>(),
        reason: 'the transcript load is pending',
      );

      await c.downloadFileOverBle(OfflineFileEntry(fileId: id, sizeBytes: 20));

      // The colliding old export moved to `.quarantine/` byte-identically.
      final newBytes = File(oldPath).readAsBytesSync();
      expect(newBytes, hasLength(160));
      final preserved = _quarantineFiles(id, suffix: '.opus');
      expect(preserved, hasLength(1));
      final preservedPath = preserved.single.path;
      expect(File(preservedPath).readAsBytesSync(), oldBytes);

      // Now let the startup transcript merge run and its persist settle.
      gate.complete();
      await c.transcriptsReady;
      await _drainTranscriptWrites();

      final disk = _readDiskJson();
      final byPath = disk['byPath'];
      expect(
        byPath is Map ? byPath[preservedPath] : null,
        'old recording transcript',
        reason: 'the persisted transcript table keeps the old transcript on '
            'the preserved copy',
      );
      expect(
        c.transcriptForPath(preservedPath),
        'old recording transcript',
        reason: 'the transcript that belonged to the old bytes follows them '
            'to the preserved copy even when the startup load was pending',
      );
      expect(
        c.transcriptForFileId(id),
        isNull,
        reason: 'the id-keyed transcript describes the old recording only',
      );
      expect(
        c.transcriptForPath(oldPath),
        isNull,
        reason: 'the published path holds the new recording, not the old one',
      );
    },
  );

  test(
    'positive control: a collision publish after the transcript load keeps '
    'the old transcript on the preserved copy',
    () async {
      final id = _nextId();
      final oldPath = await _writeExport(id, bytes: List<int>.filled(320, 0x55));
      final oldBytes = File(oldPath).readAsBytesSync();
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: <String, String>{oldPath: 'old recording transcript'},
          byFileId: <int, String>{id: 'old recording transcript'},
          aliasesByPath: const <String, Map<String, String>>{},
          aliasesByFileId: const <int, Map<String, String>>{},
        ),
      );

      final ble = _ScriptedBle()..responseFrames = 1;
      addTearDown(ble.dispose);
      final c = _controller(ble);
      await _until(() => c.settingsReady, reason: 'settings loaded');
      await _until(() => c.localLibraryLoaded, reason: 'local exports loaded');
      await c.transcriptsReady;
      expect(c.transcriptForPath(oldPath), 'old recording transcript');

      await c.downloadFileOverBle(OfflineFileEntry(fileId: id, sizeBytes: 20));

      final preserved = _quarantineFiles(id, suffix: '.opus');
      expect(preserved, hasLength(1));
      final preservedPath = preserved.single.path;
      expect(File(preservedPath).readAsBytesSync(), oldBytes);
      expect(c.transcriptForPath(preservedPath), 'old recording transcript');
      expect(c.transcriptForFileId(id), isNull);
      expect(c.transcriptForPath(oldPath), isNull);
      await _drainTranscriptWrites();
      final disk = _readDiskJson();
      final byPath = disk['byPath'];
      expect(
        byPath is Map ? byPath[preservedPath] : null,
        'old recording transcript',
      );
    },
  );
}

// ── harness ──────────────────────────────────────────────────────────────

RecorderController _controller(_ScriptedBle ble) {
  final c = RecorderController(
    loadPersistedState: true,
    ble: ble,
    wifi: _SilentWifi(),
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  addTearDown(c.dispose);
  c
    ..connected = true
    ..encryptReady = true
    ..bound = true
    ..phase = AppPhase.ready
    ..autoRealtime = false;
  return c;
}

Future<String> _writeExport(int id, {required List<int> bytes}) async {
  await _root.exportsDir.create(recursive: true);
  final path = p.join(_root.exportsDir.path, '$id.opus');
  await File(path).writeAsBytes(bytes, flush: true);
  return path;
}

void _writeTranscriptsJson(Map<String, dynamic> data) {
  final file = _root.transcriptsFile;
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(jsonEncode(data), flush: true);
}

Map<String, dynamic> _readDiskJson() {
  final file = _root.transcriptsFile;
  if (!file.existsSync()) return <String, dynamic>{};
  final raw = file.readAsStringSync();
  if (raw.trim().isEmpty) return <String, dynamic>{};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
  } catch (_) {}
  return <String, dynamic>{};
}

Future<void> _drainTranscriptWrites() async {
  for (var i = 0; i < 10; i++) {
    try {
      await TranscriptStore.debugDrainPendingWrites();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

List<File> _quarantineFiles(int id, {String? suffix}) {
  final dir = Directory(p.join(_root.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const <File>[];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    if (!name.startsWith('$id.quarantined-')) return false;
    if (name.endsWith('.key.json')) return false;
    if (suffix != null && !name.endsWith(suffix)) return false;
    return true;
  }).toList();
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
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

void _deleteIfExists(String path) {
  try {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.directory) {
      Directory(path).deleteSync(recursive: true);
    } else {
      File(path).deleteSync();
    }
  } catch (_) {}
}

// ── scripted BLE wire ────────────────────────────────────────────────────

class _ScriptedBle extends BleService {
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast();
  final List<int> downloads = <int>[];
  int responseFrames = 1;
  bool _closed = false;

  void _emit(int id, Uint8List raw) {
    if (_closed || _packets.isClosed) return;
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: id,
        payload: Uint8List(0),
      ),
    );
  }

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (frame.length <= 8 ||
        frame[5] != RxCmd.transportType ||
        frame[6] != RxCmd.fileHeadId) {
      return;
    }
    final raw = Uint8List.fromList(frame);
    downloads.add(readU32Le(raw, 13));
    _emit(RxCmd.fileHeadId, Uint8List(10));
    for (var seq = 0; seq < responseFrames; seq++) {
      _emit(RxCmd.fileSliceId, _plainFrame(seq));
    }
    _emit(RxCmd.fileDoneId, Uint8List(10));
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
  }
}

class _SilentWifi extends WifiExportService {
  _SilentWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;
}

// One 166 B plaintext slice: seq u32 LE, flags, 160 B data, trailing pad.
Uint8List _sliceFrame(int seq, Uint8List payload) {
  final raw = Uint8List(175);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, payload);
  return raw;
}

// Plaintext frame accepted by the short-head path: byte 0 is 0xbc, byte 1
// carries the seq so ordering mistakes are visible.
Uint8List _plainFrame(int seq) {
  final payload = Uint8List(160);
  payload[0] = 0xbc;
  payload[1] = (seq + 1) & 0xFF;
  payload.fillRange(2, 160, 0x5a);
  return _sliceFrame(seq, payload);
}
