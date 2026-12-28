// A late ASR write for one selected recording that lands during a batch
// delete, after that recording's own path-keyed cleanup ran but before the
// revoke pass: both transcript indexes and speaker aliases must still be
// cleared in memory and on disk.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;
late File _journalFile;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('late_asr_batch_window_');
    _journalFile = File(
      p.join(_root.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
    if (_journalFile.existsSync()) _journalFile.deleteSync();
    if (_root.exportsDir.existsSync()) {
      for (final entity in _root.exportsDir.listSync(recursive: true)) {
        if (entity is Directory) continue;
        try {
          entity.deleteSync();
        } catch (_) {}
      }
    }
  });

  test(
    'batch delete drops a late final and speaker alias stored after an '
    'earlier path was cleaned up',
    () async {
    final store = TakeIdentityStore(debugFile: _journalFile);
    addTearDown(store.close);
    final ble = _FakeBle();
    addTearDown(ble.dispose);
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _controller(ble, store, asr);
    addTearDown(c.dispose);
    final idA = _newFileId();
    final idB = _newFileId();
    await c.setAsrEnabled(true);
    final tokenA = await _beginAppTake(c, ble, fileId: idA, sequences: [0, 1]);
    final refA = await _currentRef(c, idA);
    final pathA = await _exportPath(c, idA);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(refA) && !c.recordingView(refA).audioLocked,
      reason: 'pending final A',
    );
    await _until(() => c.canStartRecording, reason: 'ready for take B');
    await _beginAppTake(c, ble, fileId: idB, sequences: [0, 1]);
    final refB = await _currentRef(c, idB);
    final pathB = await _exportPath(c, idB);
    await _stopFlow(c, ble);
    await _until(
      () => c.isTranscribingReference(refB) && !c.recordingView(refB).audioLocked,
      reason: 'pending final B',
    );

    final entered = Completer<void>();
    final release = Completer<void>();
    RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
      if (candidate != pathB) return;
      if (!entered.isCompleted) entered.complete();
      await release.future;
    };
    addTearDown(() {
      RecorderController.debugDeleteBeforeUnlinkGate = null;
      if (!release.isCompleted) release.complete();
    });

    final deleteFuture = c.deleteLocalExports([pathA, pathB]);
    await entered.future.timeout(const Duration(seconds: 5));
    expect(File(pathA).existsSync(), isFalse, reason: 'A already unlinked');
    final speakerLine =
        '\u8bf4\u8bdd\u4eba 1\uff1alater speaker line';
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: tokenA,
        fileId: idA,
        text: speakerLine,
        segments: [
          TranscriptSegment(startMs: 0, endMs: 400, text: speakerLine),
        ],
      ),
    );
    await _until(
      () => c.transcriptsByPath[pathA] == speakerLine,
      reason: 'late final stored in the batch window',
    );
    await c.renameTranscriptSpeaker(pathA, '1', 'Alice');
    release.complete();
    final result = await deleteFuture;
    expect(result.deleted, 2);
    expect(result.failed, isEmpty);
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(c.transcriptsByFileId[idA], isNull, reason: 'id index clean');
    expect(disk.byFileId[idA], isNull, reason: 'disk id index clean');
    expect(
      c.transcriptsByPath[pathA],
      isNull,
      reason: 'in-memory path index must not keep the deleted text',
    );
    expect(
      disk.byPath[pathA],
      isNull,
      reason: 'disk path index must not keep the deleted text',
    );
    expect(
      c.transcriptSegmentsByPath.containsKey(pathA),
      isFalse,
      reason: 'in-memory path segments must not keep the deleted text',
    );
    expect(
      disk.segmentsByPath.containsKey(pathA),
      isFalse,
      reason: 'disk path segments must not keep the deleted text',
    );
    expect(
      c.speakerAliasesByPath.containsKey(pathA),
      isFalse,
      reason: 'in-memory alias for a deleted path must be cleared',
    );
    expect(
      disk.aliasesByPath.containsKey(pathA),
      isFalse,
      reason: 'disk alias for a deleted path must be cleared',
    );
    expect(
      c.transcriptForPath(pathA),
      isNull,
      reason: 'deleted path must not resolve to the late text',
    );
  });
}

RecorderController _controller(
  _FakeBle ble,
  TakeIdentityStore store,
  AsrService asr,
) {
  final fixedNow = DateTime.now();
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    clock: () => fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  c
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready
    ..activeDevice = ScannedDevice(
      id: 'DEV-PROBE',
      name: 'Recorder DEV-PROBE',
      rssi: -50,
    );
  return c;
}

Future<int> _beginAppTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const [0],
}) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );
  for (final seq in sequences) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * 160,
    reason: 'bytes received for $fileId',
  );
  final token = c.realtimeState.takeToken;
  expect(token, isNotNull);
  return token!;
}

Future<void> _stopFlow(RecorderController c, _FakeBle ble) async {
  if (c.recording) {
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
  }
  ble.emitFileDone();
  await _until(() => !c.realtimeState.active);
}

Future<RecordingReference> _currentRef(RecorderController c, int fileId) async {
  await _until(
    () =>
        c.currentRecordingReference != null &&
        c.currentRecordingReference!.fileId == fileId,
    reason: 'current session bound to $fileId',
  );
  return c.currentRecordingReference!;
}

Future<String> _exportPath(RecorderController c, int fileId) async {
  await _until(() => c.localPathsByFileId[fileId] != null);
  return c.localPathsByFileId[fileId]!;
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

int _fileIdCounter = 0;
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _fileIdCounter++;
}

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  bool? deviceInfoRecording = false;
  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<bool> get connectionState => _connection.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('not connected');
    if (_isCmd(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() {
          if (_closed) return;
          emitDeviceInfo(recording);
        });
      }
      return;
    }
    if (_isCmd(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      final data = ByteData(2 + 8);
      data.setUint16(0, 0, Endian.little);
      Timer.run(() {
        if (_closed) return;
        _emit(
          _packet(
            RxCmd.transportTypeAlt,
            RxCmd.fileListId,
            payload: data.buffer.asUint8List(),
          ),
        );
      });
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (_closed) return;
        _emit(_packet(RxCmd.transportType, RxCmd.deleteId));
      });
      return;
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  void _emit(DecodedPacket packet) {
    if (_closed || _packets.isClosed) return;
    _packets.add(packet);
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _emit(_packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw));
  }

  void emitRecordStatus(int fileId) => _emit(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload));
  }

  void emitSlice(int seq, {int fill = 0x11}) => _emit(
    _packet(
      RxCmd.transportType,
      RxCmd.fileSliceId,
      raw: _sliceRaw(seq, fill: fill),
    ),
  );

  void emitFileDone() => _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));
}

class _FakeAsr extends AsrService {
  _FakeAsr() : super.forTesting();
  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);
  int startCalls = 0;
  int stopCalls = 0;
  int probeCalls = 0;
  final List<int> startTakeTokens = <int>[];
  final List<({int token, int fileId})> bindFileCalls = [];
  final List<int> stopTakeTokens = <int>[];
  @override
  AsrSettings settings = const AsrSettings();
  @override
  Future<AsrSettings> loadSettings() async => settings;
  @override
  Future<void> setEnabled(bool enabled) async {}
  void emit(AsrEvent event) => _events.add(event);
  void setHealth(AsrServiceHealth value) => _health.value = value;
  @override
  Stream<AsrEvent> get events => _events.stream;
  @override
  ValueListenable<AsrServiceHealth> get health => _health;
  @override
  Future<AsrAvailability> probe() async {
    probeCalls++;
    if (_health.value == AsrServiceHealth.unknown) {
      _health.value = AsrServiceHealth.stopped;
    }
    return const AsrAvailability.ok();
  }

  @override
  void start() => startCalls++;
  @override
  Future<void> stop({Duration grace = const Duration(milliseconds: 400)}) async {
    stopCalls++;
    if (_health.value == AsrServiceHealth.starting ||
        _health.value == AsrServiceHealth.ready) {
      _health.value = AsrServiceHealth.stopped;
    }
  }

  @override
  void startTake(int takeToken, {int? fileId}) => startTakeTokens.add(takeToken);
  @override
  void bindFile(int takeToken, int fileId) =>
      bindFileCalls.add((token: takeToken, fileId: fileId));
  @override
  void stopTake(int takeToken) => stopTakeTokens.add(takeToken);
  @override
  void pauseTake(int takeToken) {}
  @override
  void resumeTake(int takeToken) {}
}

Uint8List _sliceRaw(int seq, {int fill = 0x11}) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw[14] = 0xbc;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return raw;
}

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

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;
