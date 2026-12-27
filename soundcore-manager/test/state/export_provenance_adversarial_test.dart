// Interleaving probes for export provenance ownership.
//
// A BLE pull is bound to the recorder that owns its link: the controller
// stamps `deviceId` on the pull before it starts and the shared publisher
// records the published export under that device. An active-recorder switch
// can land after the publish commit has already happened (a `connect` to
// another recorder is allowed while the background transfer is running) and
// before the controller records the verified download. The bytes still came
// from the first recorder, so the second recorder must not end up owning the
// local copy, and the first recorder must keep its copy.
//
// Everything here is offline and deterministic: a scripted in-memory BLE
// wire, the controller's real puller and publisher over an injected
// provenance index, and an isolated temporary root.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_ScriptedBle> _bles = <_ScriptedBle>[];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_export_provenance_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    try {
      if (await _root.exportsDir.exists()) {
        await _root.exportsDir.delete(recursive: true);
      }
    } catch (_) {}
    try {
      if (await _root.settingsFile.exists()) await _root.settingsFile.delete();
    } catch (_) {}
  });

  tearDown(() async {
    for (final controller in _controllers) {
      try {
        controller.dispose();
      } catch (_) {}
    }
    _controllers.clear();
    for (final ble in _bles) {
      try {
        await ble.dispose();
      } catch (_) {}
    }
    _bles.clear();
  });

  test(
    'a background pull whose publish committed before the active recorder '
    'switched stays owned by the recorder that owned the pull',
    () async {
      final id = _newFileId();
      final path = _root.exportPath(id);
      final ble = _ScriptedBle()..responseFrames = 1;
      _bles.add(ble);
      final index = ExportProvenanceIndex(enabled: false);
      final deviceA = _device('recorder-A');
      final deviceB = _device('recorder-B');

      late _SwitchingPull pull;
      ExportProvenanceRecord? publishedRecord;
      RecorderController? controller;
      pull = _SwitchingPull(
        packets: ble.packets,
        write: ble.writeCommand,
        crypto: DeviceCrypto(),
        publisher: LocalExportPublisher(index: index),
        afterPublish: (publishedPath) {
          // The publish commit has already recorded the export for the
          // device that owned the pull (A). Model the synchronous effect of a
          // `connect(B)` landing right after that commit: the active device
          // becomes B before the controller records the verified download.
          publishedRecord = index.recordFor(publishedPath);
          controller!.activeDevice = deviceB;
        },
      );

      final c = _controller(ble: ble, index: index, pull: pull);
      controller = c;
      await _until(
        () => c.activeDevice?.id == 'recorder-A',
        reason: 'persisted device restored',
      );
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready
        ..autoRealtime = true
        ..autoGenerateWav = false;

      ble.emitSingleListPage(<int, int>{id: 20});
      await _until(
        () => pull.calls.isNotEmpty,
        reason: 'background pull started for the listed file',
      );
      // Let the background pass finish its post-pull bookkeeping.
      await _until(
        () => c.exportedPaths.contains(path),
        reason: 'published export registered in the catalogue',
      );
      await _until(
        () => !c.autoTransferActive,
        reason: 'background pass finished',
      );

      // The publisher bound the commit to the device that owned the pull.
      expect(
        publishedRecord,
        isNotNull,
        reason: 'the pull published through the shared publisher',
      );
      expect(
        publishedRecord!.deviceId,
        'recorder-A',
        reason: 'the publish record belongs to the device that owned the link',
      );
      expect(publishedRecord!.identity, greaterThanOrEqualTo(1));

      // Ownership answers follow: B must not treat A's copy as its own.
      expect(c.activeDevice?.id, 'recorder-B');
      expect(
        c.hasLocalExportCopyFresh(id),
        isFalse,
        reason: 'device B must not treat the copy pulled from A as its own '
            'saved copy',
      );

      // The controller then recorded the verified download with the active
      // device at that moment (B) instead of keeping the pull's binding.
      final afterRecord = index.recordFor(path);
      expect(afterRecord, isNotNull);
      expect(
        afterRecord!.deviceId,
        'recorder-A',
        reason: 'the verified-download record keeps the pull device, not the '
            'device that became active afterwards',
      );
      expect(
        afterRecord.identity,
        publishedRecord!.identity,
        reason: 'the publisher identity must not be replaced for the same '
            'verified bytes',
      );
      c.activeDevice = deviceA;
      expect(
        c.hasLocalExportCopyFresh(id),
        isTrue,
        reason: 'device A keeps the copy its link pulled',
      );
    },
  );

  test(
    'positive control: a background pull with no device switch keeps one '
    'publisher record owned by the pulling device',
    () async {
      final id = _newFileId();
      final path = _root.exportPath(id);
      final ble = _ScriptedBle()..responseFrames = 1;
      _bles.add(ble);
      final index = ExportProvenanceIndex(enabled: false);

      late _SwitchingPull pull;
      ExportProvenanceRecord? publishedRecord;
      pull = _SwitchingPull(
        packets: ble.packets,
        write: ble.writeCommand,
        crypto: DeviceCrypto(),
        publisher: LocalExportPublisher(index: index),
        afterPublish: (publishedPath) {
          publishedRecord = index.recordFor(publishedPath);
        },
      );

      final c = _controller(ble: ble, index: index, pull: pull);
      await _until(
        () => c.activeDevice?.id == 'recorder-A',
        reason: 'persisted device restored',
      );
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready
        ..autoRealtime = true
        ..autoGenerateWav = false;

      ble.emitSingleListPage(<int, int>{id: 20});
      await _until(
        () => pull.calls.isNotEmpty,
        reason: 'background pull started for the listed file',
      );
      await _until(
        () => c.exportedPaths.contains(path),
        reason: 'published export registered in the catalogue',
      );
      await _until(
        () => !c.autoTransferActive,
        reason: 'background pass finished',
      );

      expect(publishedRecord, isNotNull);
      expect(publishedRecord!.deviceId, 'recorder-A');
      final afterRecord = index.recordFor(path);
      expect(afterRecord, isNotNull);
      expect(afterRecord!.deviceId, 'recorder-A');
      expect(
        afterRecord.identity,
        publishedRecord!.identity,
        reason: 'the publisher record is kept for unchanged verified bytes',
      );
      expect(c.hasLocalExportCopyFresh(id), isTrue);
      c.activeDevice = _device('recorder-B');
      expect(
        c.hasLocalExportCopyFresh(id),
        isFalse,
        reason: 'another recorder never owns the copy',
      );
    },
  );
}

// ── fakes ────────────────────────────────────────────────────────────────

/// The controller's real puller, with an optional hook that runs after the
/// publish committed and before the controller resumes its verified-download
/// bookkeeping.
class _SwitchingPull extends BleFilePull {
  _SwitchingPull({
    required super.packets,
    required super.write,
    required super.crypto,
    required super.publisher,
    required this.afterPublish,
  });

  final void Function(String publishedPath) afterPublish;
  final List<int> calls = <int>[];

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    calls.add(file.fileId);
    final path = await super.pullFile(
      file,
      timeout: timeout,
      onProgress: onProgress,
      onTransportStart: onTransportStart,
      stillValid: stillValid,
    );
    afterPublish(path);
    return path;
  }
}

class _ScriptedBle extends BleService {
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast();
  int responseFrames = 1;
  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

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

  /// Emits an unsolicited single-page 1A/0E inventory: [entries] maps file id
  /// to the raw list size units the device reports (20 per 20 ms frame).
  void emitSingleListPage(Map<int, int> entries) {
    if (_closed || _packets.isClosed) return;
    final data = ByteData(2 + entries.length * 8 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      data.setUint32(offset + 4, entry.value, Endian.little);
      offset += 8;
    }
    data.setUint32(offset, 0, Endian.little);
    data.setUint32(offset + 4, 0, Endian.little);
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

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
    final requested = readU32Le(raw, 13);
    _emit(RxCmd.fileHeadId, Uint8List(10));
    for (var seq = 0; seq < responseFrames; seq++) {
      _emit(RxCmd.fileSliceId, _plainFrame(seq));
    }
    _emit(RxCmd.fileDoneId, Uint8List(10));
    // Reference the requested id so a misdirected response is visible.
    assert(requested >= 0);
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
  }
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

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 5000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

RecorderController _controller({
  required _ScriptedBle ble,
  required ExportProvenanceIndex index,
  required BleFilePull pull,
}) {
  final c = RecorderController(
    loadPersistedState: true,
    ble: ble,
    blePull: pull,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async =>
        (bound: false, device: _device('recorder-A'), info: null),
    deviceStartProbeTimeout: const Duration(milliseconds: 30),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  _controllers.add(c);
  return c;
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
