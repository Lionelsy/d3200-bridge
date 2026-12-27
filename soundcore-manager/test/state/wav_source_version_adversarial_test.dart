// Interleaving probes for WAV derivative source versioning and its in-flight
// lock.
//
// The controller tracks an in-flight WAV conversion as the in-flight lock
// (`_finalizingRecordings`): while a conversion runs, delete/rename/explicit
// export must fail closed because the converter is still reading the source
// `.opus`. A take that pauses while its pause-time conversion is still held,
// then resumes, appends frames and stops, queues a second (finalize) conversion
// behind the first. When the first conversion settles, the lock must stay held
// for the second one.
//
// Everything here runs against a temporary app root with synthetic frames and
// an injected gated converter; no device, socket or fixed port is involved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;
late File _journalFile;
late Directory _settingsDir;


const String _deviceId = 'DEV-A';

const int _frameBytes = 160;

/// One 1A08 slice: 9-byte prefix + [seq u32][flags][TOC 0xbc][fill…].
Uint8List _sliceRaw(int seq, {int fill = 0x11}) {
  final raw = Uint8List(9 + 4 + 1 + _frameBytes);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw[14] = 0xbc;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return raw;
}

/// The bytes the stream writes for [count] frames of [fill] (TOC then payload).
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

/// Fake link for one process: answers the start probe, list requests and the
/// delete ACK the controller needs.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = <List<int>>[];

  bool connectedFlag = true;

  /// Every emit and deferred `Timer.run` callback checks this: a write queued
  /// when the controller disposed must never add to a closed controller.
  bool _closed = false;

  /// `null` means "never answer getDeviceInfo".
  bool? deviceInfoRecording = false;

  /// 1B/0E inventory: file id → payload bytes. The trailer names the current
  /// transport file.
  Map<int, int> listEntries = <int, int>{};
  int? listCurrentFileId;
  int? listCurrentDuration;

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
    writes.add(List<int>.from(frame));
    if (_isCmd(frame, 0x01, 0x01)) {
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
      Timer.run(() {
        if (_closed) return;
        emitListPage();
      });
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (_closed) return;
        emitDeleteAck();
      });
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

  List<List<int>> get deleteFrames => writes
      .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.deleteId))
      .toList();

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

  void emitDeleteAck() => _emit(_packet(RxCmd.transportType, RxCmd.deleteId));

  /// A complete 1B/0E page with the current-transport trailer.
  void emitListPage() {
    final entries = listEntries;
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.key + 1, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    data.setUint32(offset, listCurrentFileId ?? 0, Endian.little);
    data.setUint32(offset + 4, listCurrentDuration ?? 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportTypeAlt,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  /// An unsolicited single-page 1A/0E inventory: [entries] maps file id →
  /// list size units.
  void emitSingleListPage(Map<int, int> entries) {
    final data = ByteData(2 + entries.length * 8 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    data.setUint32(offset, 0, Endian.little);
    data.setUint32(offset + 4, 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportType,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

/// Injected `.opus → .wav` converter.
///
/// A held call captures the input length and reads the head, then blocks
/// before reading the tail: the opus can grow (append) or be replaced while
/// the conversion is still in flight. Failing calls throw instead of
/// publishing anything.
class _GatedWavConverter {
  final List<String> calls = <String>[];

  /// Input lengths of conversions that published a WAV.
  final List<int> inputBytes = <int>[];

  /// Input lengths every call observed at open time (including failures).
  final List<int> attemptedBytes = <int>[];

  final Completer<void> firstOpened = Completer<void>();
  final Completer<void> secondOpened = Completer<void>();

  /// Block call 1 / call 2 between the head read and the tail read.
  bool holdFirst = true;
  bool holdSecond = false;

  /// 1-based call indices that throw instead of publishing a WAV.
  final Set<int> failCalls = <int>{};

  Completer<void>? _firstRelease;
  Completer<void>? _secondRelease;

  bool _isHeld(int callIndex) =>
      (callIndex == 1 && holdFirst) || (callIndex == 2 && holdSecond);

  Future<String> call(String path) async {
    calls.add(path);
    final callIndex = calls.length;
    final input = await File(path).open();
    var open = true;
    try {
      final length = await input.length();
      attemptedBytes.add(length);
      final head = await input.read(length < 12 ? length : 12);
      Uint8List body;
      if (_isHeld(callIndex)) {
        final gate = Completer<void>();
        if (callIndex == 1) {
          _firstRelease = gate;
          if (!firstOpened.isCompleted) firstOpened.complete();
        } else {
          _secondRelease = gate;
          if (!secondOpened.isCompleted) secondOpened.complete();
        }
        await gate.future;
        final tail = length > head.length
            ? await input.read(length - head.length)
            : Uint8List(0);
        body = Uint8List.fromList(<int>[...head, ...tail]);
      } else {
        await input.setPosition(0);
        body = await input.read(length);
      }
      await input.close();
      open = false;
      if (failCalls.contains(callIndex)) {
        throw StateError('synthetic converter failure on call $callIndex');
      }
      final marker = String.fromCharCode(65 + ((callIndex - 1) % 26));
      final published = await _publishWav(path, 'WAV-$marker:', body);
      // Record only once the publish chain (part write → delete → rename) is
      // on disk: an entry means "published", not merely "read".
      inputBytes.add(body.length);
      return published;
    } finally {
      if (open) {
        await input.close();
      }
    }
  }

  void releaseFirst() {
    final gate = _firstRelease;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void releaseSecond() {
    final gate = _secondRelease;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  /// Models `OpusWave.convertRawFile`: write `.wav.part`, delete an existing
  /// `<id>.wav` and rename the part into place.
  Future<String> _publishWav(
    String opusPath,
    String marker,
    Uint8List body,
  ) async {
    final wavPath =
        '${opusPath.substring(0, opusPath.length - '.opus'.length)}.wav';
    final partial = File('$wavPath.part');
    await partial.writeAsBytes(<int>[
      ...utf8.encode(marker),
      ...body,
    ], flush: true);
    final wav = File(wavPath);
    if (await wav.exists()) await wav.delete();
    await partial.rename(wavPath);
    return wavPath;
  }
}

/// A file pull that publishes a complete synthetic `.opus` of its own: it
/// writes the payload to a temporary sibling and renames it into place, so a
/// conversion that already opened the previous inode keeps reading the old
/// bytes (atomic replacement, never an in-place overwrite).
int _fileIdCounter = 0;

/// A fixed future base (inside the RTC window and never earlier than the take
/// start) plus a process-wide counter: file ids stay unique without depending
/// on the wall clock.
const int _fileIdBaseSeconds = 1900000000;

int _newFileId() => _fileIdBaseSeconds + _fileIdCounter++;

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

File _export(int fileId) => File(_testRoot.exportPath(fileId));

String _wavPath(int fileId) => p.join(_testRoot.exportsDir.path, '$fileId.wav');

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  return store;
}

RecorderController _controller(
  _FakeBle ble,
  TakeIdentityStore store, {
  Future<String> Function(String path)? wavConverter,
  BleFilePull? blePull,
  bool loadPersistedState = false,
}) {
  final controller = RecorderController(
    loadPersistedState: loadPersistedState,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    blePull: blePull,
    takeIdentityStore: store,
    wavConverter: wavConverter,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  // No device answers the ECDH handshake in these tests.
  controller.encryptReady = true;
  controller.connected = true;
  controller.phase = AppPhase.ready;
  controller.activeDevice = _device(_deviceId);
  controller.autoRealtime = false;
  controller.autoGenerateWav = true;
  // A test take must never arm a real device delete.
  controller.setAutoDeleteDeviceRecordings(false);
  addTearDown(controller.dispose);
  return controller;
}

/// A controller that loads the persisted settings, local catalogue and export
/// provenance from the shared test root, as the next app launch does.
Future<RecorderController> _persistedController(
  _FakeBle ble,
  TakeIdentityStore store, {
  Future<String> Function(String path)? wavConverter,
  BleFilePull? blePull,
  bool autoGenerateWav = true,
}) async {
  final controller = _controller(
    ble,
    store,
    wavConverter: wavConverter,
    blePull: blePull,
    loadPersistedState: true,
  );
  await _until(() => controller.settingsReady, reason: 'settings loaded');
  await _until(
    () => controller.localLibraryLoaded,
    reason: 'local exports loaded',
  );
  if (controller.autoGenerateWav != autoGenerateWav) {
    controller.setAutoGenerateWav(autoGenerateWav);
  }
  return controller;
}

/// Waits for the first controller's asynchronous export-provenance flush to
/// land before a second controller loads the same root. Returns as soon as the
/// persisted index holds every [expected] `(basename, sourceBytes)` record and
/// no [absent] basename; never fails, so the assertions that follow report
/// the real behaviour (a build that persists nothing simply reaches them
/// after the bounded wait).
Future<int> _beginAppTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const [0],
  int fill = 0x11,
}) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );
  for (final seq in sequences) {
    ble.emitSlice(seq, fill: fill);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * _frameBytes,
    reason: 'bytes received for $fileId',
  );
  await _waitOpusFrames(
    _export(fileId),
    sequences.length,
    reason: 'bytes written to disk for $fileId',
  );
  final token = c.realtimeState.takeToken;
  expect(token, isNotNull, reason: 'the live session carries a take token');
  return token!;
}

/// App stop (`0x82 00`) → status 0 → 1A0A `done`.
Future<void> _finishAppTake(RecorderController c, _FakeBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
  );
}

/// Stops an App take whose stream the pause settle already finalized: status 0
/// is the terminal proof, and no `1A0A done` follows an inactive sink.
void _stageList(
  _FakeBle ble, {
  required int fileId,
  required int sizeBytes,
  required int? duration,
}) {
  ble.listEntries = {fileId: sizeBytes};
  ble.listCurrentFileId = fileId;
  ble.listCurrentDuration = duration;
}

/// Publishes one inventory generation and waits until the controller used it.
Future<void> _reportList(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  required int sizeBytes,
  required int? duration,
}) async {
  for (var attempt = 0; attempt < 4; attempt++) {
    _stageList(ble, fileId: fileId, sizeBytes: sizeBytes, duration: duration);
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c.refreshDeviceFiles();
    if (c.files.any((entry) => entry.fileId == fileId)) return;
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
  fail('the inventory never published $fileId');
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final stopwatch = Stopwatch()..start();
  while (!predicate()) {
    if (stopwatch.elapsed > timeout) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _untilFileLength(File file, int expected, {String? reason}) =>
    _until(
      () => file.existsSync() && file.lengthSync() == expected,
      reason:
          '${reason ?? 'file length'} '
          '($expected bytes in ${p.basename(file.path)})',
    );

Future<void> _waitOpusFrames(File file, int frames, {String? reason}) =>
    _untilFileLength(
      file,
      frames * _frameBytes,
      reason: reason ?? '$frames opus frame(s) on disk',
    );

/// Waits until [fileId]'s `.opus` holds exactly [fills] (TOC + payload).
Future<void> _pausePastSettle(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  required int frames,
  int durationSec = 40,
}) async {
  await _reportList(
    c,
    ble,
    fileId: fileId,
    sizeBytes: frames * _frameBytes,
    duration: durationSec,
  );
  await c.pauseRecord();
  ble.emitStatus(2);
  await _until(
    () => c.recordingPaused,
    timeout: const Duration(seconds: 8),
    reason: 'the App pause is applied',
  );
  await _until(
    () =>
        !c.realtimeState.active &&
        c.realtimeState.finalizeReason == 'recording_paused',
    timeout: const Duration(seconds: 8),
    reason: 'the pause settle finalized the sink',
  );
}

/// Resumes the same take and waits for the stream to reopen on [fileId].
Future<void> _resumeSameTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  required int frames,
  int durationSec = 41,
}) async {
  _stageList(
    ble,
    fileId: fileId,
    sizeBytes: frames * _frameBytes,
    duration: durationSec,
  );
  await c.resumeRecord();
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    timeout: const Duration(seconds: 8),
    reason: 'the App resume reopens the same file',
  );
  expect(c.realtimeState.resumedSession, isTrue);
  expect(c.realtimeState.bytesReceived, frames * _frameBytes);
  expect(c.realtimeState.quarantinedPath, isNull);
}

/// Emits one resumed slice and waits for it to reach disk.
Future<void> _appendSlice(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  required int seq,
  required int fill,
  required int totalFrames,
}) async {
  ble.emitSlice(seq, fill: fill);
  await _until(
    () => c.realtimeState.bytesReceived == totalFrames * _frameBytes,
    reason: 'resumed slice $seq is appended',
  );
  await _waitOpusFrames(
    _export(fileId),
    totalFrames,
    reason: 'the resumed slice reached disk',
  );
}

/// Asserts the id resolves to the complete `.opus` for playback/detail and
/// that sharing muxes that exact file into the share directory.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_wav_source_version_adv_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_wav_source_version_adv_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    try {
      await AppSettingsStore.debugDrainPendingWrites().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {}
    await AppSettingsStore.save(
      const AppSettings(autoRealtime: false, autoDeleteDeviceRecordings: false),
    );
    for (final path in [
      _journalFile.path,
      '${_journalFile.path}.bak',
      _testRoot.deviceFile.path,
      '${_testRoot.deviceFile.path}.bak',
    ]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    final provenance = await AppPaths.supportFile('export_provenance.json');
    for (final path in [
      provenance.path,
      '${provenance.path}.bak',
      '${provenance.path}.tmp',
      '${provenance.path}.corrupt',
      '${provenance.path}.bak.corrupt',
    ]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    final quarantine = Directory(
      p.join(_testRoot.exportsDir.path, '.quarantine'),
    );
    if (await quarantine.exists()) {
      await quarantine.delete(recursive: true);
    }
    if (await _testRoot.exportsDir.exists()) {
      for (final file in _testRoot.exportsDir.listSync().whereType<File>()) {
        await file.delete();
      }
    }
    if (await _testRoot.shareDir.exists()) {
      await _testRoot.shareDir.delete(recursive: true);
    }
  });

  test(
    'positive control: delete is refused while a pause-time conversion is held',
    () async {
      final fileId = _newFileId();
      final converter = _GatedWavConverter()..holdFirst = true;
      addTearDown(converter.releaseFirst);
      final store = _newStore();
      await store.load();
      final ble = _FakeBle();
      final c = await _persistedController(
        ble,
        store,
        wavConverter: converter.call,
        autoGenerateWav: true,
      );
      final opusPath = _export(fileId).path;

      await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
      await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
      await converter.firstOpened.future;

      final result = await c.deleteLocalExports(<String>[opusPath]);
      expect(
        result.deleted,
        0,
        reason: 'delete must fail closed while the pause-time conversion runs',
      );
      expect(result.failed, hasLength(1));
      expect(File(opusPath).existsSync(), isTrue);
      converter.releaseFirst();
      await _until(
        () => !c.recordingView(RecordingReference(fileId: fileId)).finalizing,
        reason: 'the held conversion settled',
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'a finalize conversion queued behind a held pause conversion keeps the '
    'recording locked against delete',
    () async {
      final fileId = _newFileId();
      final converter = _GatedWavConverter()
        ..holdFirst = true
        ..holdSecond = true;
      addTearDown(converter.releaseFirst);
      addTearDown(converter.releaseSecond);
      final store = _newStore();
      await store.load();
      final ble = _FakeBle();
      final c = await _persistedController(
        ble,
        store,
        wavConverter: converter.call,
        autoGenerateWav: true,
      );
      final opusPath = _export(fileId).path;

      await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
      await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
      await converter.firstOpened.future;

      // Resume, append one frame, then stop while the pause conversion is
      // still held: the final conversion for the grown source waits for the
      // first one to settle.
      await _resumeSameTake(c, ble, fileId: fileId, frames: 2);
      await _appendSlice(
        c,
        ble,
        fileId: fileId,
        seq: 2,
        fill: 0x33,
        totalFrames: 3,
      );
      await _finishAppTake(c, ble);

      converter.releaseFirst();
      await converter.secondOpened.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
      expect(
        converter.calls,
        hasLength(2),
        reason: 'the final conversion opened for the grown source',
      );

      // The second (finalize) conversion is now in flight and held. The
      // recording is still being converted, so delete must fail closed.
      final result = await c.deleteLocalExports(<String>[opusPath]);
      expect(
        result.deleted,
        0,
        reason: 'delete must fail closed while the queued finalize '
            'conversion is still running',
      );
      expect(
        result.failed,
        hasLength(1),
        reason: 'the refused delete reports the recording as in use',
      );
      expect(
        File(opusPath).existsSync(),
        isTrue,
        reason: 'the .opus being converted must not be deleted',
      );

      converter.releaseSecond();
      await _until(
        () => c.exportedPaths.contains(_wavPath(fileId)),
        reason: 'the final conversion published its WAV',
      );
      expect(c.localPathFor(fileId), _wavPath(fileId));
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
