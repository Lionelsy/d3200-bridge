// WAV derivative versioning across a long pause and resume.
//
// A recording that pauses for longer than the stream's settle delay produces a
// WAV of the bytes received so far. When the same take then resumes and
// appends frames, the source `.opus` grows: the earlier WAV is no longer a
// faithful derivative and must stop being the preferred artifact at once. A
// conversion that captured the pre-resume source may only publish and become
// preferred while that captured source is still the current one; otherwise its
// output is quarantined and the complete `.opus` stays preferred for
// playback, sharing, offline transcription and after a restart.
//
// Timing is built with an injected converter gate, never with a sleep that
// hopes a race lands the right way.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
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
Uint8List _frames(int count, {int fill = 0x11}) {
  final bytes = Uint8List(count * _frameBytes);
  for (var frame = 0; frame < count; frame++) {
    bytes[frame * _frameBytes] = 0xbc;
    for (var i = 1; i < _frameBytes; i++) {
      bytes[frame * _frameBytes + i] = fill;
    }
  }
  return bytes;
}

bool _framesMatch(List<int> bytes, List<int> fills) {
  if (bytes.length != fills.length * _frameBytes) return false;
  for (var frame = 0; frame < fills.length; frame++) {
    final offset = frame * _frameBytes;
    if (bytes[offset] != 0xbc) return false;
    for (var i = 1; i < _frameBytes; i++) {
      if (bytes[offset + i] != fills[frame]) return false;
    }
  }
  return true;
}

void _expectFrames(
  List<int> bytes, {
  required List<int> fills,
  String? reason,
}) {
  expect(bytes.length, fills.length * _frameBytes, reason: reason);
  for (var frame = 0; frame < fills.length; frame++) {
    final chunk = bytes.sublist(frame * _frameBytes, (frame + 1) * _frameBytes);
    expect(
      chunk.first,
      0xbc,
      reason: '${reason ?? ''} frame $frame has the CELT TOC'.trim(),
    );
    expect(
      chunk.skip(1).every((value) => value == fills[frame]),
      isTrue,
      reason:
          '${reason ?? ''} frame $frame payload must be '
                  '0x${fills[frame].toRadixString(16)}'
              .trim(),
    );
  }
}

bool _hasPrefix(List<int> bytes, String prefix) {
  final expected = utf8.encode(prefix);
  if (bytes.length < expected.length) return false;
  for (var i = 0; i < expected.length; i++) {
    if (bytes[i] != expected[i]) return false;
  }
  return true;
}

/// The bytes the fake converter writes for [frames] frames behind its marker.
int _wavBytesLength(int frames) =>
    utf8.encode('WAV-A:').length + frames * _frameBytes;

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
class _FakeDownloadPull extends BleFilePull {
  _FakeDownloadPull({
    required this.exportsDir,
    required List<Uint8List> payloads,
  }) : _payloads = List<Uint8List>.of(payloads),
       super(
         packets: const Stream<DecodedPacket>.empty(),
         write: (_) async {},
         crypto: DeviceCrypto(),
       );

  final Directory exportsDir;
  final List<Uint8List> _payloads;
  int callCount = 0;
  final Completer<void> firstStarted = Completer<void>();
  final Completer<void> secondStarted = Completer<void>();

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    final index = callCount++;
    if (index == 0 && !firstStarted.isCompleted) firstStarted.complete();
    if (index == 1 && !secondStarted.isCompleted) secondStarted.complete();
    onTransportStart?.call();
    if (index >= _payloads.length) {
      throw StateError('unexpected extra pull for ${file.fileId}');
    }
    await exportsDir.create(recursive: true);
    final target = p.join(exportsDir.path, '${file.fileId}.opus');
    final temp = File('$target.synthetic.part');
    await temp.writeAsBytes(_payloads[index], flush: true);
    await temp.rename(target);
    return target;
  }
}

class _ConversionOutcome {
  const _ConversionOutcome({this.path, this.error});
  final String? path;
  final Object? error;
}

/// Awaits a conversion and reports either its returned path or its error
/// without surfacing an unhandled asynchronous error while a gate is held.
Future<_ConversionOutcome> _awaitConversion(Future<String> future) async {
  try {
    return _ConversionOutcome(path: await future);
  } catch (error) {
    return _ConversionOutcome(error: error);
  }
}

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

List<File> _quarantinedFiles(int fileId, {String? suffix}) {
  final dir = Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const [];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    if (!name.startsWith('$fileId.quarantined-')) return false;
    if (name.endsWith('.key.json')) return false;
    if (suffix != null && !name.endsWith(suffix)) return false;
    return true;
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
}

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
Future<void> _waitForPersistedProvenance({
  required List<({String name, int sourceBytes})> expected,
  List<String> absent = const [],
  Duration timeout = const Duration(milliseconds: 1500),
}) async {
  final file = await AppPaths.supportFile('export_provenance.json');
  final deadline = DateTime.now().add(timeout);
  var stable = 0;
  while (DateTime.now().isBefore(deadline)) {
    if (file.existsSync()) {
      try {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map &&
            decoded['version'] == 1 &&
            decoded['records'] is List) {
          final rows = (decoded['records'] as List).whereType<Map>().toList();
          String? basenameOf(Map row) {
            final path = row['path'];
            return path is String ? p.basename(path) : null;
          }

          bool has(String name, int sourceBytes) => rows.any(
            (row) =>
                basenameOf(row) == name && row['sourceBytes'] == sourceBytes,
          );
          final ok =
              expected.every((row) => has(row.name, row.sourceBytes)) &&
              absent.every(
                (name) => !rows.any((row) => basenameOf(row) == name),
              );
          if (ok) {
            stable++;
            if (stable >= 2) return;
          } else {
            stable = 0;
          }
        }
      } catch (_) {
        stable = 0;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Disposes [previous], waits for its persisted provenance and returns a fresh
/// controller loading the same root with automatic WAV generation off.
Future<RecorderController> _restartController({
  required RecorderController previous,
  required Future<String> Function(String path)? wavConverter,
  required List<({String name, int sourceBytes})> expectedRecords,
  List<String> absentRecords = const [],
  BleFilePull? blePull,
}) async {
  previous.dispose();
  await _waitForPersistedProvenance(
    expected: expectedRecords,
    absent: absentRecords,
  );
  final ble = _FakeBle();
  final store = _newStore();
  await store.load();
  return _persistedController(
    ble,
    store,
    wavConverter: wavConverter,
    blePull: blePull,
    autoGenerateWav: false,
  );
}

/// App start (`probe=false`) + 1A06 + [sequences].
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
Future<void> _stopPausedAppTake(RecorderController c, _FakeBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(
    () => !c.recording && !c.recordingPaused,
    reason: 'the device confirmed the paused take stop',
  );
  await Future<void>.delayed(const Duration(milliseconds: 20));
}

/// Stages the next inventory answer. Call *before* `emitStatus(1)`.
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
Future<void> _untilOpusFrames(int fileId, List<int> fills, {String? reason}) =>
    _until(() {
      final file = _export(fileId);
      if (!file.existsSync()) return false;
      try {
        return _framesMatch(file.readAsBytesSync(), fills);
      } catch (_) {
        return false;
      }
    }, reason: reason ?? 'opus frames $fills on disk');

/// Long device-confirmed pause: wait for the >2 s settle to finalize the
/// stream and start whichever pause-time conversion the controller runs.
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
Future<void> _expectPlaybackAndShareResolveOpus(
  RecorderController c,
  int fileId,
  String opusPath, {
  required List<int> fills,
}) async {
  expect(
    c.localPathFor(fileId),
    opusPath,
    reason: 'localPathFor must resolve the complete .opus',
  );
  expect(
    c.localPathsByFileId[fileId],
    opusPath,
    reason: 'localPathsByFileId must resolve the complete .opus',
  );
  final view = c.recordingView(RecordingReference(fileId: fileId));
  expect(
    view.path,
    opusPath,
    reason:
        'recordingView (playback / offline transcription entry) '
        'must resolve the complete .opus',
  );
  final opusBytes = File(opusPath).readAsBytesSync();
  expect(opusBytes.length, fills.length * _frameBytes);
  _expectFrames(opusBytes, fills: fills);
  final shared = await c.prepareLocalSharePaths([opusPath]);
  final oggPath = p.join(_testRoot.shareDir.path, '$fileId.ogg');
  expect(shared, [
    oggPath,
  ], reason: 'sharing the .opus muxes it into an Ogg sidecar');
  expect(
    File(oggPath).readAsBytesSync(),
    equals(OggOpus.muxRawFrames(opusBytes)),
    reason: 'the shared Ogg carries every frame of the complete .opus',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_wav_source_version_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_wav_source_version_settings_',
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

  test('auto WAV off during a long pause: resuming appends and the complete '
      '.opus is the preferred artifact before and after restart', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = false;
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
    final wavPath = _wavPath(fileId);

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _pausePastSettle(c, ble, fileId: fileId, frames: 2);

    // The pause-time conversion finished and registered a short WAV.
    await _until(
      () => c.exportedPaths.contains(wavPath),
      reason: 'the paused take WAV is registered',
    );
    expect(c.localPathFor(fileId), wavPath);
    expect(File(wavPath).lengthSync(), _wavBytesLength(2));
    final pauseWav = File(wavPath).readAsBytesSync();
    expect(_hasPrefix(pauseWav, 'WAV-A:'), isTrue);
    _expectFrames(
      pauseWav.sublist(utf8.encode('WAV-A:').length),
      fills: const [0x11, 0x11],
    );

    // "Keep a WAV copy" is switched off during the pause.
    c.setAutoGenerateWav(false);

    await _resumeSameTake(c, ble, fileId: fileId, frames: 2);
    await _appendSlice(
      c,
      ble,
      fileId: fileId,
      seq: 2,
      fill: 0x33,
      totalFrames: 3,
    );

    // The resumed frame advanced the source: the old WAV must leave the
    // preferred slot at once, while the take is still recording.
    expect(
      c.localPathFor(fileId),
      opusPath,
      reason:
          'appending frames to a resumed same take advances the source '
          'and the pre-resume WAV leaves the preferred slot immediately',
    );
    expect(c.localPathsByFileId[fileId], opusPath);
    expect(
      File(opusPath).lengthSync(),
      3 * _frameBytes,
      reason: 'the preferred .opus holds every received frame on disk',
    );
    _expectFrames(
      File(opusPath).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33],
    );
    // Demoted, never moved: the WAV stays at its canonical path untouched
    // and nothing is quarantined for a same-take resume.
    expect(File(wavPath).existsSync(), isTrue);
    expect(File(wavPath).lengthSync(), _wavBytesLength(2));
    expect(_quarantinedFiles(fileId), isEmpty);

    await _finishAppTake(c, ble);
    expect(
      converter.calls,
      hasLength(1),
      reason: 'auto WAV generation stayed off for the final stop',
    );
    expect(c.localPathFor(fileId), opusPath);
    expect(
      File(c.localPathFor(fileId)!).lengthSync(),
      3 * _frameBytes,
      reason: 'the preferred path on disk is the full source length',
    );
    await _expectPlaybackAndShareResolveOpus(
      c,
      fileId,
      opusPath,
      fills: const [0x11, 0x11, 0x33],
    );

    // Restart from the same test root with the healthy persisted index.
    final second = await _restartController(
      previous: c,
      wavConverter: converter.call,
      expectedRecords: [
        (name: '$fileId.opus', sourceBytes: 3 * _frameBytes),
        (name: '$fileId.wav', sourceBytes: 2 * _frameBytes),
      ],
    );
    expect(
      second.localPathFor(fileId),
      opusPath,
      reason:
          'after restart the stale WAV must not outrank the complete '
          '.opus',
    );
    expect(second.localPathsByFileId[fileId], opusPath);
    expect(
      second.recordingView(RecordingReference(fileId: fileId)).path,
      opusPath,
    );
    expect(File(second.localPathFor(fileId)!).lengthSync(), 3 * _frameBytes);
    _expectFrames(
      File(second.localPathFor(fileId)!).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33],
    );
    expect(
      converter.calls,
      hasLength(1),
      reason: 'catalogue loading must never start a conversion',
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('a pause-time conversion held across a resume is quarantined and never '
      'becomes the preferred artifact before or after restart', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = true;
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
    final wavPath = _wavPath(fileId);

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
    await converter.firstOpened.future;

    await _resumeSameTake(c, ble, fileId: fileId, frames: 2);
    await _appendSlice(
      c,
      ble,
      fileId: fileId,
      seq: 2,
      fill: 0x33,
      totalFrames: 3,
    );
    expect(
      c.localPathFor(fileId),
      opusPath,
      reason: 'the resumed append already selects the complete .opus',
    );

    // Let the held pause-time conversion publish its 320-byte snapshot.
    converter.releaseFirst();
    await _until(
      () =>
          converter.inputBytes.isNotEmpty &&
          !c.recordingView(RecordingReference(fileId: fileId)).finalizing,
      reason: 'the held conversion settled',
    );

    expect(
      c.localPathFor(fileId),
      opusPath,
      reason:
          'a conversion that captured only the pre-resume source must '
          'not become the preferred artifact',
    );
    expect(c.localPathsByFileId[fileId], opusPath);
    expect(c.recordingView(RecordingReference(fileId: fileId)).path, opusPath);
    expect(
      c.exportedPaths.where((path) => path.endsWith('.wav')),
      isEmpty,
      reason: 'the stale conversion output is not a catalogue row',
    );
    expect(
      File(wavPath).existsSync(),
      isFalse,
      reason: 'the stale WAV is moved out of the exports directory',
    );
    final quarantined = _quarantinedFiles(fileId, suffix: '.wav');
    expect(
      quarantined,
      hasLength(1),
      reason: 'the stale output is preserved in the quarantine directory',
    );
    final staleWav = quarantined.single.readAsBytesSync();
    expect(
      _hasPrefix(staleWav, 'WAV-A:'),
      isTrue,
      reason: 'the quarantined bytes are the converted pre-resume snapshot',
    );
    _expectFrames(
      staleWav.sublist(utf8.encode('WAV-A:').length),
      fills: const [0x11, 0x11],
    );
    expect(converter.inputBytes, [2 * _frameBytes]);
    expect(
      File(opusPath).lengthSync(),
      3 * _frameBytes,
      reason: 'the preferred .opus on disk holds every resumed frame',
    );
    _expectFrames(
      File(opusPath).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33],
    );
    expect(_quarantinedFiles(fileId), hasLength(1));

    // The final stop runs with automatic WAV generation off, so the stale
    // result stays the only conversion of this take.
    c.setAutoGenerateWav(false);
    await _finishAppTake(c, ble);
    expect(converter.calls, hasLength(1));
    expect(c.localPathFor(fileId), opusPath);
    expect(c.exportedPaths.where((path) => path.endsWith('.wav')), isEmpty);

    final second = await _restartController(
      previous: c,
      wavConverter: converter.call,
      expectedRecords: [(name: '$fileId.opus', sourceBytes: 3 * _frameBytes)],
      absentRecords: ['$fileId.wav'],
    );
    expect(
      second.localPathFor(fileId),
      opusPath,
      reason:
          'after restart the quarantined pause-time WAV must not '
          'reappear; the complete .opus stays preferred',
    );
    expect(
      second.exportedPaths.where((path) => path.endsWith('.wav')),
      isEmpty,
    );
    expect(
      second.recordingView(RecordingReference(fileId: fileId)).path,
      opusPath,
    );
    expect(_quarantinedFiles(fileId, suffix: '.wav'), hasLength(1));
    _expectFrames(
      File(second.localPathFor(fileId)!).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33],
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('positive control: with keep-a-WAV-copy on, a long pause without a resume keeps the '
      'complete WAV preferred in memory and after restart', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = false;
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
    final wavPath = _wavPath(fileId);

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
    await _until(
      () => c.exportedPaths.contains(wavPath),
      reason: 'the pause-time WAV is registered',
    );

    expect(
      c.localPathFor(fileId),
      wavPath,
      reason: 'a current WAV of the same source stays preferred',
    );
    expect(c.localPathsByFileId[fileId], wavPath);
    expect(c.recordingView(RecordingReference(fileId: fileId)).path, wavPath);
    expect(File(wavPath).lengthSync(), _wavBytesLength(2));
    final wav = File(wavPath).readAsBytesSync();
    expect(_hasPrefix(wav, 'WAV-A:'), isTrue);
    _expectFrames(
      wav.sublist(utf8.encode('WAV-A:').length),
      fills: const [0x11, 0x11],
    );
    expect(File(opusPath).lengthSync(), 2 * _frameBytes);

    // Stop without resuming; auto WAV is off for the final stop so the
    // pause-time WAV stays the newest conversion.
    c.setAutoGenerateWav(false);
    await _stopPausedAppTake(c, ble);
    expect(converter.calls, hasLength(1));
    expect(c.localPathFor(fileId), wavPath);
    expect(await c.prepareLocalSharePaths([c.localPathFor(fileId)!]), [
      wavPath,
    ], reason: 'a preferred WAV is shared as-is, without re-muxing an .opus');
    expect(_quarantinedFiles(fileId), isEmpty);

    final second = await _restartController(
      previous: c,
      wavConverter: converter.call,
      expectedRecords: [
        (name: '$fileId.opus', sourceBytes: 2 * _frameBytes),
        (name: '$fileId.wav', sourceBytes: 2 * _frameBytes),
      ],
    );
    expect(
      second.localPathFor(fileId),
      wavPath,
      reason:
          'a WAV whose captured source still matches the .opus keeps '
          'its tie preference after restart',
    );
    expect(
      second.recordingView(RecordingReference(fileId: fileId)).path,
      wavPath,
    );
    expect(File(wavPath).lengthSync(), _wavBytesLength(2));
    expect(File(opusPath).lengthSync(), 2 * _frameBytes);
    _expectFrames(
      File(wavPath).readAsBytesSync().sublist(utf8.encode('WAV-A:').length),
      fills: const [0x11, 0x11],
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('positive control: a final stop after a resume may prefer a WAV converted from the '
      'complete source', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = false;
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
    final wavPath = _wavPath(fileId);

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
    await _until(
      () => c.exportedPaths.contains(wavPath),
      reason: 'the pause-time WAV is registered',
    );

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
    await _until(
      () =>
          converter.inputBytes.length == 2 &&
          converter.inputBytes.last == 3 * _frameBytes &&
          !c.recordingView(RecordingReference(fileId: fileId)).finalizing,
      reason: 'the final conversion regenerated the WAV from every frame',
    );

    expect(converter.calls, hasLength(2));
    expect(converter.inputBytes, [2 * _frameBytes, 3 * _frameBytes]);
    expect(
      c.localPathFor(fileId),
      wavPath,
      reason: 'a WAV converted from the complete source may be preferred',
    );
    expect(File(wavPath).lengthSync(), _wavBytesLength(3));
    final wav = File(wavPath).readAsBytesSync();
    expect(_hasPrefix(wav, 'WAV-B:'), isTrue);
    _expectFrames(
      wav.sublist(utf8.encode('WAV-B:').length),
      fills: const [0x11, 0x11, 0x33],
    );
    expect(
      _quarantinedFiles(fileId),
      isEmpty,
      reason: 'the same take overwrites its own WAV in place',
    );
    expect(File(opusPath).lengthSync(), 3 * _frameBytes);
    _expectFrames(
      File(opusPath).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33],
    );
    expect(await c.prepareLocalSharePaths([c.localPathFor(fileId)!]), [
      wavPath,
    ]);

    final second = await _restartController(
      previous: c,
      wavConverter: converter.call,
      expectedRecords: [
        (name: '$fileId.opus', sourceBytes: 3 * _frameBytes),
        (name: '$fileId.wav', sourceBytes: 3 * _frameBytes),
      ],
    );
    expect(second.localPathFor(fileId), wavPath);
    expect(
      second.recordingView(RecordingReference(fileId: fileId)).path,
      wavPath,
    );
    expect(File(wavPath).lengthSync(), _wavBytesLength(3));
    _expectFrames(
      File(wavPath).readAsBytesSync().sublist(utf8.encode('WAV-B:').length),
      fills: const [0x11, 0x11, 0x33],
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('a failed conversion after a resume leaves the complete .opus preferred '
      'for playback, sharing and after restart', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()
      ..holdFirst = false
      ..failCalls.add(2);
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
    final wavPath = _wavPath(fileId);

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
    await _until(
      () => c.exportedPaths.contains(wavPath),
      reason: 'the pause-time WAV is registered',
    );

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
    await _until(
      () =>
          converter.calls.length == 2 &&
          converter.attemptedBytes.length == 2 &&
          !c.recordingView(RecordingReference(fileId: fileId)).finalizing,
      reason: 'the final conversion failed on the complete source',
    );
    expect(converter.attemptedBytes, [2 * _frameBytes, 3 * _frameBytes]);
    expect(converter.inputBytes, [2 * _frameBytes]);

    expect(
      c.localPathFor(fileId),
      opusPath,
      reason:
          'when the conversion fails the complete .opus is what '
          'playback, sharing and offline transcription resolve',
    );
    await _expectPlaybackAndShareResolveOpus(
      c,
      fileId,
      opusPath,
      fills: const [0x11, 0x11, 0x33],
    );
    expect(
      _quarantinedFiles(fileId),
      isEmpty,
      reason: 'no conversion output was produced, so nothing is quarantined',
    );
    expect(File(wavPath).existsSync(), isTrue);
    expect(
      File(wavPath).lengthSync(),
      _wavBytesLength(2),
      reason: 'the stale WAV is demoted in place, not overwritten or moved',
    );

    final second = await _restartController(
      previous: c,
      wavConverter: converter.call,
      expectedRecords: [
        (name: '$fileId.opus', sourceBytes: 3 * _frameBytes),
        (name: '$fileId.wav', sourceBytes: 2 * _frameBytes),
      ],
    );
    expect(
      second.localPathFor(fileId),
      opusPath,
      reason:
          'after restart the stale WAV must not outrank the complete '
          '.opus',
    );
    expect(second.localPathsByFileId[fileId], opusPath);
    expect(
      second.recordingView(RecordingReference(fileId: fileId)).path,
      opusPath,
    );
    expect(File(second.localPathFor(fileId)!).lengthSync(), 3 * _frameBytes);
    _expectFrames(
      File(second.localPathFor(fileId)!).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33],
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('conversions that complete after a second resume are both stale and '
      'quarantined', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()
      ..holdFirst = true
      ..holdSecond = true;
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
    final wavPath = _wavPath(fileId);

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
    await converter.firstOpened.future;

    await _resumeSameTake(c, ble, fileId: fileId, frames: 2);
    await _appendSlice(
      c,
      ble,
      fileId: fileId,
      seq: 2,
      fill: 0x33,
      totalFrames: 3,
    );

    await _pausePastSettle(c, ble, fileId: fileId, frames: 3, durationSec: 41);
    await _resumeSameTake(c, ble, fileId: fileId, frames: 3, durationSec: 42);
    await _appendSlice(
      c,
      ble,
      fileId: fileId,
      seq: 3,
      fill: 0x55,
      totalFrames: 4,
    );
    _expectFrames(
      await File(opusPath).readAsBytes(),
      fills: const [0x11, 0x11, 0x33, 0x55],
    );

    converter.releaseFirst();
    // The second conversion may only open once the first settles; wait long
    // enough for a busy machine but proceed (the call-count assertion below
    // fails) when an implementation wrongly shares the held conversion.
    await converter.secondOpened.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {},
    );
    converter.releaseSecond();
    await _until(
      () =>
          !c.recordingView(RecordingReference(fileId: fileId)).finalizing &&
          (converter.calls.length == 1 ||
              _quarantinedFiles(fileId, suffix: '.wav').length >= 2),
      reason: 'both stale conversions settled',
    );

    expect(
      c.localPathFor(fileId),
      opusPath,
      reason:
          'no conversion that captured a superseded source may become '
          'preferred, even after a second resume',
    );
    expect(
      c.exportedPaths.where((path) => path.endsWith('.wav')),
      isEmpty,
      reason: 'no stale WAV is a catalogue row',
    );
    expect(
      converter.calls,
      hasLength(2),
      reason:
          'a conversion for different source bytes must not share the '
          'held conversion',
    );
    final quarantined = _quarantinedFiles(fileId, suffix: '.wav');
    expect(quarantined, hasLength(2));
    final byLength = {
      for (final file in quarantined) file.lengthSync(): file.readAsBytesSync(),
    };
    expect(byLength.keys.toSet(), {_wavBytesLength(2), _wavBytesLength(4)});
    final firstStale = byLength[_wavBytesLength(2)]!;
    expect(_hasPrefix(firstStale, 'WAV-A:'), isTrue);
    _expectFrames(
      firstStale.sublist(utf8.encode('WAV-A:').length),
      fills: const [0x11, 0x11],
    );
    final secondStale = byLength[_wavBytesLength(4)]!;
    expect(_hasPrefix(secondStale, 'WAV-B:'), isTrue);
    _expectFrames(
      secondStale.sublist(utf8.encode('WAV-B:').length),
      fills: const [0x11, 0x11, 0x33, 0x55],
    );
    expect(File(wavPath).existsSync(), isFalse);
    expect(File(opusPath).lengthSync(), 4 * _frameBytes);
    _expectFrames(
      File(opusPath).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33, 0x55],
    );

    c.setAutoGenerateWav(false);
    await _finishAppTake(c, ble);
    expect(converter.calls, hasLength(2));
    await _expectPlaybackAndShareResolveOpus(
      c,
      fileId,
      opusPath,
      fills: const [0x11, 0x11, 0x33, 0x55],
    );

    final restarted = await _restartController(
      previous: c,
      wavConverter: converter.call,
      expectedRecords: [(name: '$fileId.opus', sourceBytes: 4 * _frameBytes)],
      absentRecords: ['$fileId.wav'],
    );
    expect(restarted.localPathFor(fileId), opusPath);
    expect(
      restarted.exportedPaths.where((path) => path.endsWith('.wav')),
      isEmpty,
    );
    expect(
      restarted.recordingView(RecordingReference(fileId: fileId)).path,
      opusPath,
    );
    expect(
      _quarantinedFiles(fileId, suffix: '.wav'),
      hasLength(2),
      reason: 'quarantined bytes are never deleted or modified',
    );
    _expectFrames(
      File(restarted.localPathFor(fileId)!).readAsBytesSync(),
      fills: const [0x11, 0x11, 0x33, 0x55],
    );
  }, timeout: const Timeout(Duration(seconds: 50)));

  test(
    'an explicit WAV export whose unrecorded source is replaced by a '
    'same-length verified download fails closed and keeps the .opus',
    () async {
      final fileId = _newFileId();
      final oldBytes = _frames(2, fill: 0x11);
      final newBytes = _frames(2, fill: 0x22);
      final pull = _FakeDownloadPull(
        exportsDir: _testRoot.exportsDir,
        payloads: [newBytes],
      );
      final converter = _GatedWavConverter()..holdFirst = true;
      final store = _newStore();
      await store.load();
      final ble = _FakeBle();
      final c = await _persistedController(
        ble,
        store,
        wavConverter: converter.call,
        blePull: pull,
        autoGenerateWav: false,
      );
      final opusPath = _export(fileId).path;
      final wavPath = _wavPath(fileId);

      // Two known devices: the unrecorded legacy file is evidence for
      // neither, so the next background pull may not assume it is complete.
      c.lastKnownDevice = _device('DEV-A');
      c.activeDevice = _device('DEV-B');
      await _export(fileId).parent.create(recursive: true);
      await _export(fileId).writeAsBytes(oldBytes, flush: true);

      final outcomeFuture = _awaitConversion(c.exportLocalAsWav(opusPath));
      await converter.firstOpened.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => fail('the explicit conversion never started'),
      );

      // A background transfer replaces the file with new content of the same
      // length: the held conversion captured the previous source.
      c.autoRealtime = true;
      ble.emitSingleListPage({fileId: 40});
      await pull.firstStarted.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('the background pull never started'),
      );
      await _until(
        () => !c.autoTransferActive,
        reason: 'the background pull finished',
      );
      await _untilOpusFrames(fileId, const [
        0x22,
        0x22,
      ], reason: 'the verified download replaced the bytes');

      converter.releaseFirst();
      final outcome = await outcomeFuture.timeout(
        const Duration(seconds: 5),
        onTimeout: () => const _ConversionOutcome(error: 'timed out'),
      );
      expect(
        outcome.path,
        isNull,
        reason:
            'a stale explicit WAV export must not return a published '
            'path; got ${outcome.path}',
      );
      expect(
        outcome.error,
        isA<StateError>(),
        reason: 'expected the fail-closed export error; got ${outcome.error}',
      );
      expect(
        (outcome.error! as StateError).message,
        M.exportWavFailed.text(AppL10n.current),
      );
      expect(
        c.errorMessage,
        M.exportWavFailed.text(AppL10n.current),
        reason: 'the failure is reported with the export-failed message',
      );

      expect(
        c.localPathFor(fileId),
        opusPath,
        reason: 'the verified download of the same length stays preferred',
      );
      await _expectPlaybackAndShareResolveOpus(
        c,
        fileId,
        opusPath,
        fills: const [0x22, 0x22],
      );
      expect(c.exportedPaths.where((path) => path.endsWith('.wav')), isEmpty);
      expect(File(wavPath).existsSync(), isFalse);
      final quarantined = _quarantinedFiles(fileId, suffix: '.wav');
      expect(quarantined, hasLength(1));
      final staleWav = quarantined.single.readAsBytesSync();
      expect(_hasPrefix(staleWav, 'WAV-A:'), isTrue);
      _expectFrames(
        staleWav.sublist(utf8.encode('WAV-A:').length),
        fills: const [0x11, 0x11],
        reason: 'the quarantined WAV holds the previous source bytes:',
      );
      expect(File(opusPath).lengthSync(), 2 * _frameBytes);

      final restarted = await _restartController(
        previous: c,
        wavConverter: converter.call,
        expectedRecords: [(name: '$fileId.opus', sourceBytes: 2 * _frameBytes)],
        absentRecords: ['$fileId.wav'],
      );
      expect(restarted.localPathFor(fileId), opusPath);
      expect(
        restarted.exportedPaths.where((path) => path.endsWith('.wav')),
        isEmpty,
      );
      expect(
        restarted.recordingView(RecordingReference(fileId: fileId)).path,
        opusPath,
      );
      _expectFrames(
        File(restarted.localPathFor(fileId)!).readAsBytesSync(),
        fills: const [0x22, 0x22],
      );
      expect(_quarantinedFiles(fileId, suffix: '.wav'), hasLength(1));
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test(
    'an explicit WAV export whose recorded source is replaced by a '
    'same-version same-length download from another device fails closed',
    () async {
      final fileId = _newFileId();
      final oldBytes = _frames(2, fill: 0x11);
      final newBytes = _frames(2, fill: 0x22);
      final pull = _FakeDownloadPull(
        exportsDir: _testRoot.exportsDir,
        payloads: [oldBytes, newBytes],
      );
      final converter = _GatedWavConverter()..holdFirst = true;
      final store = _newStore();
      await store.load();
      final ble = _FakeBle();
      final c = await _persistedController(
        ble,
        store,
        wavConverter: converter.call,
        blePull: pull,
        autoGenerateWav: false,
      );
      final opusPath = _export(fileId).path;
      final wavPath = _wavPath(fileId);

      // First verified download records the file for device A.
      c.autoRealtime = true;
      ble.emitSingleListPage({fileId: 40});
      await pull.firstStarted.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => fail('the first background pull never started'),
      );
      await _until(
        () => !c.autoTransferActive,
        reason: 'the first background pull finished',
      );
      await _untilOpusFrames(fileId, const [0x11, 0x11]);
      await _until(
        () => c.localPathFor(fileId) == opusPath,
        reason: 'the downloaded opus is registered',
      );

      final outcomeFuture = _awaitConversion(c.exportLocalAsWav(opusPath));
      await converter.firstOpened.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => fail('the explicit conversion never started'),
      );

      // Another device verifies a same-length download of the same id with
      // different content: identity changes while version and length match.
      c.lastKnownDevice = _device('DEV-A');
      c.activeDevice = _device('DEV-B');
      ble.emitSingleListPage({fileId: 40});
      await pull.secondStarted.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('the second background pull never started'),
      );
      await _until(
        () => !c.autoTransferActive,
        reason: 'the second background pull finished',
      );
      await _untilOpusFrames(fileId, const [
        0x22,
        0x22,
      ], reason: 'the second verified download replaced the bytes');

      converter.releaseFirst();
      final outcome = await outcomeFuture.timeout(
        const Duration(seconds: 5),
        onTimeout: () => const _ConversionOutcome(error: 'timed out'),
      );
      expect(
        outcome.path,
        isNull,
        reason:
            'a conversion of a superseded recording identity must not '
            'publish; got ${outcome.path}',
      );
      expect(
        outcome.error,
        isA<StateError>(),
        reason: 'expected the fail-closed export error; got ${outcome.error}',
      );
      expect(
        (outcome.error! as StateError).message,
        M.exportWavFailed.text(AppL10n.current),
      );
      expect(c.errorMessage, M.exportWavFailed.text(AppL10n.current));

      expect(c.localPathFor(fileId), opusPath);
      await _expectPlaybackAndShareResolveOpus(
        c,
        fileId,
        opusPath,
        fills: const [0x22, 0x22],
      );
      expect(c.exportedPaths.where((path) => path.endsWith('.wav')), isEmpty);
      expect(File(wavPath).existsSync(), isFalse);
      final quarantined = _quarantinedFiles(fileId, suffix: '.wav');
      expect(quarantined, hasLength(1));
      final staleWav = quarantined.single.readAsBytesSync();
      expect(_hasPrefix(staleWav, 'WAV-A:'), isTrue);
      _expectFrames(
        staleWav.sublist(utf8.encode('WAV-A:').length),
        fills: const [0x11, 0x11],
      );

      final restarted = await _restartController(
        previous: c,
        wavConverter: converter.call,
        expectedRecords: [(name: '$fileId.opus', sourceBytes: 2 * _frameBytes)],
        absentRecords: ['$fileId.wav'],
      );
      expect(restarted.localPathFor(fileId), opusPath);
      expect(
        restarted.exportedPaths.where((path) => path.endsWith('.wav')),
        isEmpty,
      );
      expect(
        restarted.recordingView(RecordingReference(fileId: fileId)).path,
        opusPath,
      );
      _expectFrames(
        File(restarted.localPathFor(fileId)!).readAsBytesSync(),
        fills: const [0x22, 0x22],
      );
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test('positive control: explicit WAV export is refused with the save-then-retry error while a '
      'just-paused take still owns the recording', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = false;
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, wavConverter: converter.call);
    c.autoGenerateWav = false;
    final opusPath = _export(fileId).path;

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _reportList(
      c,
      ble,
      fileId: fileId,
      sizeBytes: 2 * _frameBytes,
      duration: 40,
    );
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the short pause is applied',
    );
    expect(
      c.realtimeState.active,
      isTrue,
      reason: 'a short pause still holds the live transport',
    );

    final outcome = await _awaitConversion(c.exportLocalAsWav(opusPath));
    expect(outcome.path, isNull);
    expect(outcome.error, isA<StateError>());
    expect(
      (outcome.error! as StateError).message,
      M.errorSaveThenRetry.text(AppL10n.current),
    );
    expect(converter.calls, isEmpty);
    expect(File(_wavPath(fileId)).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('positive control: explicit WAV export stays refused after the pause settle finalizes the live sink', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = false;
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, wavConverter: converter.call);
    c.autoGenerateWav = false;
    final opusPath = _export(fileId).path;

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    await _pausePastSettle(c, ble, fileId: fileId, frames: 2);
    expect(c.recordingPaused, isTrue);
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'the pause settle finalized the live sink',
    );
    expect(c.realtimeState.finalizeReason, 'recording_paused');

    final outcome = await _awaitConversion(c.exportLocalAsWav(opusPath));
    expect(outcome.path, isNull);
    expect(outcome.error, isA<StateError>());
    expect(
      (outcome.error! as StateError).message,
      M.errorSaveThenRetry.text(AppL10n.current),
      reason:
          'the pause lock is not lifted by the two-second settle; the take '
          'still owns the recording until stop or resume',
    );
    expect(converter.calls, isEmpty);
    expect(File(_wavPath(fileId)).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('positive control: a legacy conversion of an unrecorded .opus keeps its WAV tie '
      'preference after restart', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = false;
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = await _persistedController(
      ble,
      store,
      wavConverter: converter.call,
      autoGenerateWav: false,
    );
    final opusPath = _export(fileId).path;
    final wavPath = _wavPath(fileId);

    await _export(fileId).parent.create(recursive: true);
    await _export(fileId).writeAsBytes(_frames(2, fill: 0x11), flush: true);

    final produced = await c.exportLocalAsWav(opusPath);
    expect(produced, wavPath);
    expect(c.localPathFor(fileId), wavPath);
    expect(File(wavPath).lengthSync(), _wavBytesLength(2));
    final wav = File(wavPath).readAsBytesSync();
    expect(_hasPrefix(wav, 'WAV-A:'), isTrue);
    _expectFrames(
      wav.sublist(utf8.encode('WAV-A:').length),
      fills: const [0x11, 0x11],
    );

    final second = await _restartController(
      previous: c,
      wavConverter: converter.call,
      expectedRecords: [(name: '$fileId.wav', sourceBytes: 2 * _frameBytes)],
    );
    expect(
      second.localPathFor(fileId),
      wavPath,
      reason:
          'an unrecorded legacy .opus and its converted WAV tie, so '
          'the WAV keeps its preference after restart',
    );
    expect(
      second.recordingView(RecordingReference(fileId: fileId)).path,
      wavPath,
    );
    expect(File(wavPath).lengthSync(), _wavBytesLength(2));
    expect(File(opusPath).lengthSync(), 2 * _frameBytes);
    _expectFrames(File(opusPath).readAsBytesSync(), fills: const [0x11, 0x11]);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('positive control: an unrecorded legacy WAV/opus pair keeps its WAV preference after '
      'restart', () async {
    final fileId = _newFileId();
    final converter = _GatedWavConverter()..holdFirst = false;
    final opusPath = _export(fileId).path;
    final wavPath = _wavPath(fileId);

    await _testRoot.exportsDir.create(recursive: true);
    await File(opusPath).writeAsBytes(_frames(2, fill: 0x11), flush: true);
    await File(wavPath).writeAsBytes(<int>[
      ...utf8.encode('WAV-A:'),
      ..._frames(2, fill: 0x11),
    ], flush: true);

    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = await _persistedController(
      ble,
      store,
      wavConverter: converter.call,
      autoGenerateWav: false,
    );

    expect(
      c.localPathFor(fileId),
      wavPath,
      reason:
          'without provenance records the legacy pair keeps the WAV '
          'preference',
    );
    expect(c.localPathsByFileId[fileId], wavPath);
    expect(c.recordingView(RecordingReference(fileId: fileId)).path, wavPath);
    expect(File(opusPath).lengthSync(), 2 * _frameBytes);
    expect(File(wavPath).lengthSync(), _wavBytesLength(2));
    expect(converter.calls, isEmpty);
    expect(_quarantinedFiles(fileId), isEmpty);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
    'a take resumed after a restart advances its source version when '
    'frames are appended, and the WAV recorded before the restart is demoted',
    () async {
      final fileId = _newFileId();
      final converter = _GatedWavConverter()..holdFirst = false;
      final store = _newStore();
      await store.load();
      final firstBle = _FakeBle();
      final first = await _persistedController(
        firstBle,
        store,
        wavConverter: converter.call,
        autoGenerateWav: true,
      );
      final opusPath = _export(fileId).path;
      final wavPath = _wavPath(fileId);

      await _beginAppTake(
        first,
        firstBle,
        fileId: fileId,
        sequences: const [0, 1],
      );
      await _pausePastSettle(first, firstBle, fileId: fileId, frames: 2);
      await _until(
        () => first.exportedPaths.contains(wavPath),
        reason: 'the pause-time WAV is registered',
      );
      expect(first.localPathFor(fileId), wavPath);
      expect(File(wavPath).lengthSync(), _wavBytesLength(2));

      // Clean shutdown while the take is still paused: the journal row stays
      // resumable and both provenance records are flushed.
      first.dispose();
      await store.flush();
      await _waitForPersistedProvenance(
        expected: [
          (name: '$fileId.opus', sourceBytes: 2 * _frameBytes),
          (name: '$fileId.wav', sourceBytes: 2 * _frameBytes),
        ],
      );

      // The next launch restores the paused take; the device reports the same
      // file as its current transport, so the take resumes and appends.
      final secondBle = _FakeBle();
      final secondStore = _newStore();
      await secondStore.load();
      final second = await _persistedController(
        secondBle,
        secondStore,
        wavConverter: converter.call,
        autoGenerateWav: true,
      );
      expect(
        second.localPathFor(fileId),
        wavPath,
        reason:
            'before the resumed frames arrive the pre-restart WAV is current',
      );
      await _reportList(
        second,
        secondBle,
        fileId: fileId,
        sizeBytes: 2 * _frameBytes,
        duration: 41,
      );
      await _until(
        () =>
            second.realtimeState.active &&
            second.realtimeState.fileId == fileId &&
            second.realtimeState.resumedSession,
        timeout: const Duration(seconds: 8),
        reason: 'the restored take resumes after the restart',
      );
      expect(second.realtimeState.bytesReceived, 2 * _frameBytes);
      expect(second.realtimeState.quarantinedPath, isNull);

      await _appendSlice(
        second,
        secondBle,
        fileId: fileId,
        seq: 2,
        fill: 0x33,
        totalFrames: 3,
      );

      // Snapshot the in-memory preference before any persistence wait: the
      // old WAV must be demoted at once by the source-version bump.
      final preferredImmediately = second.localPathsByFileId[fileId];

      // Read the persisted provenance JSON directly.
      final provenanceFile = await AppPaths.supportFile(
        'export_provenance.json',
      );
      Map<String, Object?>? provenanceDoc;
      Map<String, Object?>? opusRecord;
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline)) {
        try {
          if (provenanceFile.existsSync()) {
            final decoded = jsonDecode(provenanceFile.readAsStringSync());
            if (decoded is Map) {
              final doc = Map<String, Object?>.from(decoded);
              final rows = doc['records'];
              if (rows is List) {
                for (final entry in rows) {
                  if (entry is! Map) continue;
                  final row = Map<String, Object?>.from(entry);
                  final path = row['path'];
                  final version = row['sourceVersion'];
                  if (path is String &&
                      p.basename(path) == '$fileId.opus' &&
                      row['role'] == 'opus' &&
                      version is int &&
                      version >= 2 &&
                      row['sourceBytes'] == 3 * _frameBytes) {
                    provenanceDoc = doc;
                    opusRecord = row;
                    break;
                  }
                }
              }
            }
          }
        } catch (_) {}
        if (opusRecord != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        provenanceDoc,
        isNotNull,
        reason:
            'the resumed take persists a provenance document whose .opus '
            'record has sourceVersion >= 2 and 3 frames of source bytes',
      );
      expect(provenanceDoc!['version'], 1);
      expect(opusRecord, isNotNull);
      expect(
        opusRecord!['sourceVersion'],
        greaterThanOrEqualTo(2),
        reason: 'appending after a restart resumes the source-version bump',
      );
      expect(opusRecord['sourceBytes'], 3 * _frameBytes);
      expect(opusRecord['bytes'], 3 * _frameBytes);
      expect(opusRecord['identity'], isA<int>());

      expect(
        preferredImmediately,
        opusPath,
        reason:
            'the WAV recorded before the restart is demoted in memory as soon '
            'as the source advances',
      );
      expect(second.localPathFor(fileId), opusPath);
      expect(second.localPathsByFileId[fileId], opusPath);
      expect(
        second.recordingView(RecordingReference(fileId: fileId)).path,
        opusPath,
      );
      // Demoted in place: the WAV keeps its bytes at the canonical path and
      // nothing is quarantined for a same-take resume.
      expect(File(wavPath).existsSync(), isTrue);
      expect(File(wavPath).lengthSync(), _wavBytesLength(2));
      final wavBytes = File(wavPath).readAsBytesSync();
      expect(_hasPrefix(wavBytes, 'WAV-A:'), isTrue);
      _expectFrames(
        wavBytes.sublist(utf8.encode('WAV-A:').length),
        fills: const [0x11, 0x11],
      );
      expect(_quarantinedFiles(fileId), isEmpty);
      expect(
        converter.calls,
        hasLength(1),
        reason: 'the resumed take was not converted again',
      );
      _expectFrames(
        File(opusPath).readAsBytesSync(),
        fills: const [0x11, 0x11, 0x33],
      );

      // The next launch still prefers the complete .opus after the restart.
      second.setAutoGenerateWav(false);
      final third = await _restartController(
        previous: second,
        wavConverter: converter.call,
        expectedRecords: [
          (name: '$fileId.opus', sourceBytes: 3 * _frameBytes),
          (name: '$fileId.wav', sourceBytes: 2 * _frameBytes),
        ],
      );
      expect(
        third.localPathFor(fileId),
        opusPath,
        reason: 'after another restart the complete .opus stays preferred',
      );
      expect(third.localPathsByFileId[fileId], opusPath);
      expect(
        third.recordingView(RecordingReference(fileId: fileId)).path,
        opusPath,
      );
      _expectFrames(
        File(opusPath).readAsBytesSync(),
        fills: const [0x11, 0x11, 0x33],
      );
      expect(File(wavPath).existsSync(), isTrue);
      expect(File(wavPath).lengthSync(), _wavBytesLength(2));
      expect(_quarantinedFiles(fileId), isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
