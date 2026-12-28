// Same-id survivor state under a keep-id delete window.
//
// Deleting one export of an id while a different recording with the same id
// survives must leave the survivor's transcript state untouched: a final from
// the survivor's own take that arrives while the deleted export's unlink is
// held lands normally, and the clear branch still removes the deleted take's
// own prior final.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;
late File _journalFile;

const String _deviceId = 'DEV-PROBE';
const String _oldSurvivor = 'old survivor transcript';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('late_asr_survivor_final_');
    Directory(p.dirname(_root.settingsFile.path)).createSync(recursive: true);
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
    if (_root.exportsDir.existsSync()) _root.exportsDir.deleteSync(recursive: true);
    if (_root.transcriptsFile.existsSync()) _root.transcriptsFile.deleteSync();
  });

  test(
    'keep-id delete keeps a survivor final that arrives while the deleted '
    'export unlink is held',
    () async {
    final id = _newFileId();
    await _root.exportsDir.create(recursive: true);
    final opusPath = p.join(_root.exportsDir.path, '$id.opus');
    final oldPath = p.join(_root.exportsDir.path, '${id}_old.opus');
    await File(opusPath).writeAsBytes(List<int>.filled(160, 0x11), flush: true);
    await File(oldPath).writeAsBytes(List<int>.filled(160, 0x22), flush: true);
    final provenance = ExportProvenanceIndex(enabled: false);
    _recordOpus(provenance, opusPath, 7);
    // Seeded survivor id-keyed state (old text).
    _root.transcriptsFile.parent.createSync(recursive: true);
    _root.transcriptsFile.writeAsStringSync(
      jsonEncode(
        TranscriptStore.encode(
          byPath: const <String, String>{},
          byFileId: <int, String>{id: _oldSurvivor},
          aliasesByPath: const <String, Map<String, String>>{},
          aliasesByFileId: const <int, Map<String, String>>{},
        ),
      ),
      flush: true,
    );
    final store = TakeIdentityStore(debugFile: _journalFile);
    addTearDown(store.close);
    await store.load();
    final deletedToken = _nextDeletedToken();
    final survivorToken = deletedToken + 1000;
    _seedFinalizedTake(
      store,
      token: deletedToken,
      fileId: id,
      exactPath: opusPath,
    );
    _seedFinalizedTake(
      store,
      token: survivorToken,
      fileId: id,
      exactPath: oldPath,
      startedAt: DateTime(2026, 1, 1, 12, 1),
    );
    final ble = _FakeBle();
    addTearDown(ble.dispose);
    final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
    final c = _newController(ble: ble, store: store, asr: asr, provenance: provenance);
    await _awaitLoaded(c);
    await c.setAsrEnabled(true);
    expect(c.localPathsByFileId[id], opusPath);
    expect(c.transcriptsByFileId[id], _oldSurvivor);

    final release = Completer<void>();
    final entered = Completer<void>();
    RecorderController.debugDeleteBeforeUnlinkGate = (candidate) async {
      if (candidate != opusPath) return;
      if (!entered.isCompleted) entered.complete();
      await release.future;
    };
    addTearDown(() {
      RecorderController.debugDeleteBeforeUnlinkGate = null;
      if (!release.isCompleted) release.complete();
    });

    final pending = c.deleteLocalExports(<String>[opusPath]);
    await entered.future;
    // The survivor recording's own final arrives while the delete is held.
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: survivorToken,
        fileId: id,
        text: 'new_survivor_final',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[id] == 'new_survivor_final',
      reason: 'survivor final stored while gate held',
    );
    expect(c.asrFinalTokenFor(id), survivorToken);

    release.complete();
    final result = await pending;
    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    await TranscriptStore.debugDrainPendingWrites();
    final disk = await TranscriptStore.load();

    expect(
      c.transcriptsByFileId[id],
      'new_survivor_final',
      reason: 'survivor final (non-revoked token) must not be rolled back',
    );
    expect(
      disk.byFileId[id],
      'new_survivor_final',
      reason: 'survivor final must persist',
    );
    expect(c.asrFinalTokenFor(id), survivorToken);
    expect(
      c.recordingView(RecordingReference(fileId: id)).text,
      'new_survivor_final',
      reason: 'the survivor view shows its own latest final',
    );
  });

  test(
    'keep-id delete clears id state that the deleted take authored',
    () async {
      final id = _newFileId();
      await _root.exportsDir.create(recursive: true);
      final opusPath = p.join(_root.exportsDir.path, '$id.opus');
      final oldPath = p.join(_root.exportsDir.path, '${id}_old.opus');
      await File(opusPath)
          .writeAsBytes(List<int>.filled(160, 0x11), flush: true);
      await File(oldPath)
          .writeAsBytes(List<int>.filled(160, 0x22), flush: true);
      final provenance = ExportProvenanceIndex(enabled: false);
      _recordOpus(provenance, opusPath, 7);
      final store = TakeIdentityStore(debugFile: _journalFile);
      addTearDown(store.close);
      await store.load();
      final deletedToken = _nextDeletedToken();
      _seedFinalizedTake(
        store,
        token: deletedToken,
        fileId: id,
        exactPath: opusPath,
      );
      final ble = _FakeBle();
      addTearDown(ble.dispose);
      final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
      final c = _newController(
        ble: ble,
        store: store,
        asr: asr,
        provenance: provenance,
      );
      await _awaitLoaded(c);
      await c.setAsrEnabled(true);

      asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: deletedToken,
          fileId: id,
          text: 'deleted_prior_text',
          segments: [
            TranscriptSegment(
              startMs: 0,
              endMs: 400,
              text: 'deleted_prior_text',
            ),
          ],
        ),
      );
      await _until(
        () => c.transcriptsByFileId[id] == 'deleted_prior_text',
        reason: 'deleted final stored before delete',
      );
      expect(c.asrFinalTokenFor(id), deletedToken);
      expect(c.transcriptsByPath[opusPath], 'deleted_prior_text');

      final result = await c.deleteLocalExports(<String>[opusPath]);
      expect(result.deleted, 1);
      expect(result.failed, isEmpty);
      expect(File(oldPath).existsSync(), isTrue);
      await TranscriptStore.debugDrainPendingWrites();
      final disk = await TranscriptStore.load();

      expect(c.transcriptsByFileId[id], isNull);
      expect(c.transcriptsByPath[opusPath], isNull);
      expect(c.transcriptSegmentsByPath.containsKey(opusPath), isFalse);
      expect(c.asrFinalTokenFor(id), isNull);
      expect(c.asrOwnerTokenFor(id), isNull);
      expect(disk.byFileId[id], isNull);
      expect(disk.byPath.containsKey(opusPath), isFalse);
      expect(disk.segmentsByPath.containsKey(opusPath), isFalse);
      expect(disk.metadata.containsKey('file:$id'), isFalse);
    },
  );
}

int _deletedTokenSeq = 920000000;
int _nextDeletedToken() => ++_deletedTokenSeq;

void _recordOpus(ExportProvenanceIndex index, String path, int identity) {
  final fp = LocalFileFingerprint.capture(path, expectedLength: 160)!;
  index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: 1,
    sourceBytes: 160,
    deviceId: _deviceId,
    bytes: 160,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

void _seedFinalizedTake(
  TakeIdentityStore store, {
  required int token,
  required int fileId,
  required String exactPath,
  DateTime? startedAt,
}) {
  final started = startedAt ?? DateTime(2026, 1, 1, 12);
  store.record(
    TakeIdentity(
      token: token,
      fileId: fileId,
      owner: TakeOwner.app,
      phase: TakePhase.finalized,
      startedAt: started,
      updatedAt: started.add(const Duration(seconds: 5)),
      exactPath: exactPath,
    ),
  );
}

class _SilentWifi extends WifiExportService {
  _SilentWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;
}

RecorderController _newController({
  required _FakeBle ble,
  required TakeIdentityStore store,
  required AsrService asr,
  ExportProvenanceIndex? provenance,
}) {
  final fixedNow = DateTime.now();
  final c = RecorderController(
    loadPersistedState: true,
    ble: ble,
    wifi: _SilentWifi(),
    exportProvenance: provenance,
    clock: () => fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    persistedDeviceLoader: () async =>
        (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  addTearDown(c.dispose);
  c
    ..connected = true
    ..encryptReady = true
    ..bound = true
    ..phase = AppPhase.ready;
  return c;
}

Future<void> _awaitLoaded(RecorderController c) async {
  await c.transcriptsReady;
  await _until(() => c.settingsReady, reason: 'settings loaded');
  await _until(() => c.localLibraryLoaded, reason: 'local exports loaded');
  await Future<void>.delayed(Duration.zero);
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
}

class _FakeAsr extends AsrService {
  _FakeAsr() : super.forTesting();
  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);
  int startCalls = 0;
  int stopCalls = 0;
  int probeCalls = 0;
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
  void startTake(int takeToken, {int? fileId}) {}
  @override
  void bindFile(int takeToken, int fileId) {}
  @override
  void stopTake(int takeToken) {}
  @override
  void pauseTake(int takeToken) {}
  @override
  void resumeTake(int takeToken) {}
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
