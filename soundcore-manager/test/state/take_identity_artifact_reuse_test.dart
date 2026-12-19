// Artifact provenance — a reused file id must never publish the previous
// take's derived WAV, and a `.bak` journal recovery must never turn a stale
// generation into append ownership.
//
// ① A `.opus → .wav` conversion that already opened the old inode but has not
//    created its output yet, while a fresh session reuses the same file id:
//    the stale WAV lands in `exports/.quarantine`, never in `exportedPaths` or
//    `localPathsByFileId`; the new take's `.opus` and its own later conversion
//    stay usable. The same holds for a token-less pull/Wi-Fi conversion (epoch
//    is the only proof there).
// ② The main journal says `finalized` while `.bak` still says `live`, and the
//    main file is corrupted: the recovered live row loads unproven and can
//    never be appended to, a same-id session opens fresh + quarantines, while
//    terminal rows from the same `.bak` still load normally.
// ③ A normal `.bak` recovery whose backup holds a terminal identity is still
//    usable, and first-run / healthy-main reads are unchanged.
// ④ The append rules still hold: App pause/resume and a device
//    `liveObserved` pause/continue append (and keep their WAV), and a real
//    stop still makes the next same-id take fresh.
//
// Timing is constructed with an injected converter gate and a corrupt journal
// file — never with a sleep that hopes a race lands the right way.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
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

void _expectFrames(List<int> bytes, {required List<int> fills}) {
  expect(bytes.length, fills.length * _frameBytes);
  for (var frame = 0; frame < fills.length; frame++) {
    final chunk = bytes.sublist(frame * _frameBytes, (frame + 1) * _frameBytes);
    expect(chunk.first, 0xbc, reason: 'frame $frame has the CELT TOC');
    expect(
      chunk.skip(1).every((value) => value == fills[frame]),
      isTrue,
      reason:
          'frame $frame payload must be 0x${fills[frame].toRadixString(16)}',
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
    if (!connectedFlag) throw StateError('未连接');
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
}

/// Injected `.opus → .wav` converter whose first call can be suspended after
/// it has opened the input inode but before it creates any output.
///
/// The open `RandomAccessFile` keeps the old inode readable after the stream
/// quarantines it (POSIX rename), which is exactly the "conversion already
/// opened the old input" shape must survive.
class _GatedWavConverter {
  final List<String> calls = <String>[];
  final List<int> inputBytes = <int>[];
  final Completer<void> firstOpened = Completer<void>();

  /// When true the first call blocks between opening the input and writing.
  /// Later calls always complete immediately.
  bool holdFirst = true;

  Completer<void>? _release;

  Future<String> call(String path) async {
    calls.add(path);
    final callIndex = calls.length;
    final input = await File(path).open();
    var open = true;
    try {
      final length = await input.length();
      final head = await input.read(length < 12 ? length : 12);
      Uint8List body;
      if (holdFirst && callIndex == 1) {
        _release = Completer<void>();
        if (!firstOpened.isCompleted) firstOpened.complete();
        await _release!.future;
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
      final published = await _publishWav(
        path,
        callIndex == 1 ? 'WAV-A:' : 'WAV-B:',
        body,
      );
      // Record only once the publish chain (part write → delete → rename) is
      // on disk. The tests wait on `inputBytes` before reading the published
      // WAV, so an entry must mean "published", not merely "read" — under a
      // fully parallel suite run the rename can still be in flight when the
      // read-side counter is already satisfied.
      inputBytes.add(body.length);
      return published;
    } finally {
      if (open) {
        await input.close();
      }
    }
  }

  void releaseFirst() {
    final gate = _release;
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
  }).toList();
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
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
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
  // This suite pins the take-bound `.wav` lifecycle (finalize/pull
  // conversions and their quarantine), so it keeps the automatic-WAV opt-in.
  controller.autoGenerateWav = true;
  // A test take must never arm a real device delete.
  controller.setAutoDeleteDeviceRecordings(false);
  addTearDown(controller.dispose);
  return controller;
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

/// Waits until [file] exists and holds exactly [expected] bytes.
///
/// `IOSink.add` only queues the slice and the in-memory `bytesReceived`
/// counter advances before the bytes reach the file, so tests must wait for
/// disk readiness before reading lengths or contents.
Future<void> _untilFileLength(
  File file,
  int expected, {
  String? reason,
}) => _until(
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

final DateTime _journalStart = DateTime(2026, 11, 26, 12, 0, 0);

TakeIdentity _take({
  required int token,
  required int? fileId,
  TakeOwner owner = TakeOwner.app,
  TakePhase phase = TakePhase.live,
  String? exactPath,
  int? transportDurationMs,
  bool identityUnproven = false,
  int updatedSeconds = 0,
}) {
  return TakeIdentity(
    token: token,
    fileId: fileId,
    owner: owner,
    phase: phase,
    startedAt: _journalStart,
    updatedAt: _journalStart.add(Duration(seconds: 2 + updatedSeconds)),
    deviceSerial: _deviceId,
    transportDurationMs: transportDurationMs,
    exactPath: exactPath,
    identityUnproven: identityUnproven,
  );
}

/// Creates one private journal directory per store-level test.
Future<({Directory dir, File journal})> _journalInTemp(String prefix) async {
  final dir = await Directory.systemTemp.createTemp(prefix);
  addTearDown(() async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });
  return (dir: dir, journal: File(p.join(dir.path, 'take_identity.json')));
}

Future<Map<String, dynamic>> _readJson(File file) async {
  final raw = await file.readAsString();
  return jsonDecode(raw) as Map<String, dynamic>;
}

List<Map<String, dynamic>> _journalRows(Map<String, dynamic> raw) {
  final takes = raw['takes'];
  if (takes is! List) return const [];
  return takes.whereType<Map>().map((row) {
    return row.map((key, value) => MapEntry('$key', value));
  }).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_take_artifacts_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_take_artifact_settings_',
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
    if (await _journalFile.exists()) await _journalFile.delete();
    final bak = File('${_journalFile.path}.bak');
    if (await bak.exists()) await bak.delete();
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
  });

  group('reused file id vs. an in-flight WAV conversion', () {
    test('① a final conversion that already opened the old input cannot '
        'publish a WAV for the new take', () async {
      final fileId = _newFileId();
      final converter = _GatedWavConverter();
      final store = _newStore();
      await store.load();
      final ble = _FakeBle();
      final c = _controller(ble, store, wavConverter: converter.call);
      final opusPath = _export(fileId);
      final wavPath = _wavPath(fileId);
      final partPath = File('$wavPath.part');

      // Take A ends normally; its conversion starts and holds the old inode
      // open without creating any output.
      final tokenA = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: const [0, 1],
        fill: 0x11,
      );
      await _until(
        () => opusPath.existsSync() && opusPath.lengthSync() == 2 * _frameBytes,
        reason: 'take A wrote two frames',
      );
      await _finishAppTake(c, ble);
      await converter.firstOpened.future;
      expect(converter.calls, hasLength(1));
      expect(
        partPath.existsSync(),
        isFalse,
        reason: 'the suspended conversion must not have created its output',
      );
      expect(File(wavPath).existsSync(), isFalse);

      // Take B reuses the file id while A's converter still holds the old fd.
      final tokenB = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: const [0],
        fill: 0x22,
      );
      expect(tokenB, isNot(tokenA));
      expect(c.realtimeState.resumedSession, isFalse);
      expect(c.realtimeState.quarantinedPath, isNotNull);
      await _waitOpusFrames(
        opusPath,
        1,
        reason: 'take B wrote its frame to disk',
      );
      expect(await opusPath.length(), _frameBytes);
      _expectFrames(await opusPath.readAsBytes(), fills: const [0x22]);
      final opusQuarantine = _quarantinedFiles(fileId, suffix: '.opus');
      expect(opusQuarantine, hasLength(1));
      expect(
        await opusQuarantine.single.length(),
        2 * _frameBytes,
        reason: 'the old take keeps every byte in quarantine',
      );
      _expectFrames(
        await opusQuarantine.single.readAsBytes(),
        fills: const [0x11, 0x11],
      );

      // B's final asks for the same path. It must wait for A's post-check and
      // quarantine, so the second conversion cannot start early.
      await _finishAppTake(c, ble);
      await Future<void>.delayed(Duration.zero);
      expect(
        converter.calls,
        hasLength(1),
        reason:
            'a new conversion may not start while the old writer owns '
            'the path',
      );
      expect(File(wavPath).existsSync(), isFalse);

      // Release A: its post-check sees the reused epoch, quarantines the WAV
      // and never registers it. B's conversion then runs on B's own bytes.
      converter.releaseFirst();
      await _until(
        () => _quarantinedFiles(fileId, suffix: '.wav').isNotEmpty,
        reason: 'the stale WAV is quarantined',
      );
      await _until(
        () => c.exportedPaths.contains(wavPath),
        reason: 'the new take WAV is registered',
      );

      expect(converter.calls, hasLength(2));
      expect(converter.inputBytes, [
        2 * _frameBytes,
        _frameBytes,
      ], reason: 'A read the old inode, B read its own file');

      final wavQuarantine = _quarantinedFiles(fileId, suffix: '.wav');
      expect(wavQuarantine, hasLength(1));
      final staleWav = await wavQuarantine.single.readAsBytes();
      expect(_hasPrefix(staleWav, 'WAV-A:'), isTrue);
      _expectFrames(
        staleWav.sublist(utf8.encode('WAV-A:').length),
        fills: const [0x11, 0x11],
      );

      final freshWav = await File(wavPath).readAsBytes();
      expect(_hasPrefix(freshWav, 'WAV-B:'), isTrue);
      _expectFrames(
        freshWav.sublist(utf8.encode('WAV-B:').length),
        fills: const [0x22],
      );
      expect(
        c.localPathsByFileId[fileId],
        wavPath,
        reason: 'the id maps to the new take WAV, never to a quarantined file',
      );
      expect(
        c.exportedPaths.where((path) => path.contains('.quarantine')),
        isEmpty,
        reason: 'quarantined bytes never become catalogue rows',
      );
      await _waitOpusFrames(
        opusPath,
        1,
        reason: 'the new take kept its frame on disk',
      );
      expect(await opusPath.length(), _frameBytes);
      _expectFrames(await opusPath.readAsBytes(), fills: const [0x22]);
      expect(c.pendingDeviceDeleteCount, 0);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('① a token-less conversion is invalidated by the same '
        'fresh open (epoch is the only proof)', () async {
      final fileId = _newFileId();
      final converter = _GatedWavConverter();
      final store = _newStore();
      await store.load();
      final ble = _FakeBle();
      final c = _controller(ble, store, wavConverter: converter.call);
      final opusPath = _export(fileId);
      final wavPath = _wavPath(fileId);

      // A raw export gets a token-less conversion — the pull/Wi-Fi shape, not
      // a catalogue pass (catalogue loading no longer pre-generates WAVs).
      await opusPath.parent.create(recursive: true);
      await opusPath.writeAsBytes(_frames(2, fill: 0x11), flush: true);
      await c.refreshLocalFiles();
      final staleConversion = c.debugConvertExportToWav(
        opusPath.path,
        register: true,
        background: true,
      );
      await converter.firstOpened.future;
      expect(converter.calls, hasLength(1));
      expect(File(wavPath).existsSync(), isFalse);

      // A live session reuses the id while that conversion is suspended.
      final token = await _beginAppTake(
        c,
        ble,
        fileId: fileId,
        sequences: const [0],
        fill: 0x33,
      );
      expect(token, isNotNull);
      expect(c.realtimeState.resumedSession, isFalse);
      expect(c.realtimeState.quarantinedPath, isNotNull);
      await _waitOpusFrames(
        opusPath,
        1,
        reason: 'the token-less reuse wrote its frame to disk',
      );
      expect(await opusPath.length(), _frameBytes);
      _expectFrames(await opusPath.readAsBytes(), fills: const [0x33]);
      final opusQuarantine = _quarantinedFiles(fileId, suffix: '.opus');
      expect(opusQuarantine, hasLength(1));
      expect(await opusQuarantine.single.length(), 2 * _frameBytes);

      // Release the token-less conversion: only the epoch can reject it.
      converter.releaseFirst();
      await _until(
        () => _quarantinedFiles(fileId, suffix: '.wav').isNotEmpty,
        reason: 'the stale token-less WAV is quarantined',
      );
      // Its post-check, quarantine and (non-)registration are finished before
      // this future resolves.
      await staleConversion;
      expect(
        c.exportedPaths.where((path) => path.endsWith('$fileId.wav')),
        isEmpty,
        reason: 'a stale WAV must never be registered for the new take',
      );
      expect(c.localPathsByFileId[fileId], opusPath.path);
      final staleWav = await _quarantinedFiles(
        fileId,
        suffix: '.wav',
      ).single.readAsBytes();
      expect(_hasPrefix(staleWav, 'WAV-A:'), isTrue);
      _expectFrames(
        staleWav.sublist(utf8.encode('WAV-A:').length),
        fills: const [0x11, 0x11],
      );
      await _waitOpusFrames(
        opusPath,
        1,
        reason: 'the new take kept its frame on disk',
      );
      expect(await opusPath.length(), _frameBytes);
      _expectFrames(await opusPath.readAsBytes(), fills: const [0x33]);

      // The new take's own final conversion still works and registers.
      await _finishAppTake(c, ble);
      await _until(
        () => c.exportedPaths.contains(wavPath),
        reason: 'the new take WAV is registered after its own final',
      );
      expect(converter.calls, hasLength(2));
      expect(converter.inputBytes, [2 * _frameBytes, _frameBytes]);
      final freshWav = await File(wavPath).readAsBytes();
      expect(_hasPrefix(freshWav, 'WAV-B:'), isTrue);
      _expectFrames(
        freshWav.sublist(utf8.encode('WAV-B:').length),
        fills: const [0x33],
      );
      expect(c.pendingDeviceDeleteCount, 0);
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('journal .bak recovery', () {
    test('② a `.bak` live row loads unproven (never appendable) while its '
        'terminal rows still load', () async {
      final journaled = await _journalInTemp('anker_bak_live_');
      final journal = journaled.journal;
      final tokenA = 1700000000101;
      final tokenB = 1700000000102;
      final fileIdA = 1700000201;
      final fileIdB = 1700000202;
      final pathA = '/exports/$fileIdA.opus';
      final pathB = '/exports/$fileIdB.opus';

      final seed = TakeIdentityStore(debugFile: journal);
      await seed.load();
      seed.record(
        _take(
          token: tokenA,
          fileId: fileIdA,
          phase: TakePhase.live,
          exactPath: pathA,
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenA,
          fileId: fileIdA,
          phase: TakePhase.finalized,
          exactPath: pathA,
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenB,
          fileId: fileIdB,
          phase: TakePhase.live,
          exactPath: pathB,
          transportDurationMs: 3,
          updatedSeconds: 10,
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenB,
          fileId: fileIdB,
          phase: TakePhase.finalized,
          exactPath: pathB,
          transportDurationMs: 3,
          updatedSeconds: 11,
        ),
      );
      await seed.flush();
      await seed.close();

      // Verify the generation we are about to recover from: the main file is
      // the newer (B finalized) one, its backup still says B live.
      final mainRaw = await _readJson(journal);
      final bakRaw = await _readJson(File('${journal.path}.bak'));
      final mainB = _journalRows(mainRaw)
          .singleWhere((row) => row['token'] == tokenB);
      final bakB = _journalRows(bakRaw)
          .singleWhere((row) => row['token'] == tokenB);
      expect(mainB['phase'], 'finalized');
      expect(bakB['phase'], 'live');
      expect(
        _journalRows(bakRaw)
            .singleWhere((row) => row['token'] == tokenA)['phase'],
        'finalized',
        reason: 'the terminal generation is in the backup too',
      );

      await journal.writeAsString('{"version": 1, "takes": [', flush: true);

      final recovered = TakeIdentityStore(debugFile: journal);
      addTearDown(recovered.close);
      await recovered.load();

      expect(
        recovered.loadFailed,
        isFalse,
        reason: 'the backup is readable, so the journal is not a hard failure',
      );
      final liveB = recovered.identityForToken(tokenB);
      expect(liveB, isNotNull);
      expect(liveB!.phase, TakePhase.live);
      expect(
        liveB.identityUnproven,
        isTrue,
        reason: 'a previous generation cannot prove this take never finalized',
      );
      expect(liveB.fileId, fileIdB);
      expect(liveB.exactPath, pathB);
      expect(liveB.deviceSerial, _deviceId);
      expect(liveB.transportDurationMs, 3);
      expect(liveB.canResume, isFalse);
      expect(
        recovered.latestResumableAppTake(),
        isNull,
        reason: 'the controller restore path must not revive it',
      );

      final terminalA = recovered.identityForToken(tokenA);
      expect(terminalA, isNotNull);
      expect(terminalA!.phase, TakePhase.finalized);
      expect(
        terminalA.identityUnproven,
        isFalse,
        reason: 'terminal evidence is in-row and must not be weakened',
      );
      expect(terminalA.isTerminal, isTrue);
      expect(terminalA.exactPath, pathA);

      // Even a perfect-looking resume (same device, same file, same duration,
      // matching token) is refused because the row is unproven.
      final plan = const TakeIdentityPolicy().decideTakeOpen(
        TakeOpenFacts(
          fileId: fileIdB,
          callerToken: tokenB,
          callerOwner: TakeOwner.app,
          identity: liveB,
          deviceSerial: _deviceId,
          transportDurationMs: 3,
          deviceReportsSameFile: true,
          streamHasToken: true,
          streamToken: tokenB,
          streamLive: false,
        ),
      );
      expect(plan.mode, TakeOpenMode.fresh);
      expect(plan.identityUnproven, isTrue);

      // The next real write persists the unproven fact and, because the main
      // was damaged, writes the new generation into `.bak` instead of copying
      // the damaged main over the only good copy.
      recovered.record(
        _take(
          token: -7,
          fileId: null,
          owner: TakeOwner.device,
          phase: TakePhase.live,
          updatedSeconds: 20,
        ),
      );
      await recovered.flush();

      final mainAfter = await _readJson(journal);
      final persistedB = _journalRows(mainAfter)
          .singleWhere((row) => row['token'] == tokenB);
      expect(persistedB['phase'], 'live');
      expect(persistedB['identityUnproven'], isTrue);
      expect(
        _journalRows(mainAfter)
            .singleWhere((row) => row['token'] == tokenA)['identityUnproven'],
        isNot(true),
        reason: 'the terminal row stays proven',
      );

      final bakAfter = await _readJson(File('${journal.path}.bak'));
      expect(
        _journalRows(bakAfter).any(
          (row) => row['token'] == tokenB && row['identityUnproven'] == true,
        ),
        isTrue,
        reason: 'the refreshed backup is the new main, not the damaged file',
      );
      expect(
        _journalRows(
          bakAfter,
        ).any((row) => row['token'] == tokenA && row['phase'] == 'finalized'),
        isTrue,
      );

      final third = TakeIdentityStore(debugFile: journal);
      addTearDown(third.close);
      await third.load();
      expect(third.loadFailed, isFalse);
      expect(third.identityForToken(tokenB)!.identityUnproven, isTrue);
      expect(third.identityForToken(tokenB)!.canResume, isFalse);
      expect(
        third.latestResumableAppTake(),
        isNull,
        reason: 'a later process still refuses to append to the recovered row',
      );
      expect(third.identityForToken(tokenA)!.phase, TakePhase.finalized);
    });

    test('② a cold start from a `.bak` live row opens the reused id fresh and '
        'quarantines its artifacts', () async {
      final fileId = _newFileId();
      final opusPath = _export(fileId);
      final wavPath = _wavPath(fileId);
      final tokenA = 1700000000201;
      final tokenB = 1700000000202;

      // Build: main = A finalized + B finalized, `.bak` = A finalized + B live.
      await _testRoot.exportsDir.create(recursive: true);
      final seed = _newStore();
      await seed.load();
      seed.record(
        _take(
          token: tokenA,
          fileId: fileId + 1,
          phase: TakePhase.live,
          exactPath: _testRoot.exportPath(fileId + 1),
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenA,
          fileId: fileId + 1,
          phase: TakePhase.finalized,
          exactPath: _testRoot.exportPath(fileId + 1),
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenB,
          fileId: fileId,
          phase: TakePhase.live,
          exactPath: _testRoot.exportPath(fileId),
          transportDurationMs: 3,
          updatedSeconds: 10,
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenB,
          fileId: fileId,
          phase: TakePhase.finalized,
          exactPath: _testRoot.exportPath(fileId),
          transportDurationMs: 3,
          updatedSeconds: 11,
        ),
      );
      await seed.flush();
      await seed.close();
      await _journalFile.writeAsString(
        '{"version": 1, "takes": [',
        flush: true,
      );

      // The previous process' local artifacts are still in exports.
      await opusPath.writeAsBytes(_frames(2, fill: 0x11), flush: true);
      await File(wavPath).writeAsBytes(<int>[1, 2, 3, 4], flush: true);

      final store = _newStore();
      await store.load();
      expect(store.loadFailed, isFalse);
      expect(store.latestResumableAppTake(), isNull);

      final ble = _FakeBle();
      final c = _controller(ble, store);
      c.info = DeviceInfoModel(recording: true, recordingKnown: true);

      // The device announces the same file id the recovered live row names.
      // The row is unproven, so the start must open fresh and quarantine the
      // previous process' artifacts instead of appending to them.
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'the cold-start session is live for the reused id',
      );

      expect(c.realtimeState.takeToken, isNot(tokenB));
      expect(
        c.realtimeState.takeToken! < 0,
        isTrue,
        reason:
            'the new session is a device-key take, never the recovered '
            'App token',
      );
      expect(
        c.realtimeState.resumedSession,
        isFalse,
        reason: 'an unproven live row is never append ownership',
      );
      expect(c.realtimeState.quarantinedPath, isNotNull);
      expect(c.realtimeState.bytesReceived, 0);
      // The recovered row is not consumed: it stays the unproven live row of
      // the previous process, never the new take's identity.
      expect(store.identityForToken(tokenB)!.phase, TakePhase.live);
      expect(store.identityForToken(tokenB)!.identityUnproven, isTrue);

      final opusQuarantine = _quarantinedFiles(fileId, suffix: '.opus');
      expect(opusQuarantine, hasLength(1));
      expect(await opusQuarantine.single.length(), 2 * _frameBytes);
      _expectFrames(
        await opusQuarantine.single.readAsBytes(),
        fills: const [0x11, 0x11],
      );
      final wavQuarantine = _quarantinedFiles(fileId, suffix: '.wav');
      expect(wavQuarantine, hasLength(1));
      expect(await wavQuarantine.single.length(), 4);
      expect(await opusPath.length(), 0);
      expect(File(wavPath).existsSync(), isFalse);

      ble.emitSlice(0, fill: 0x55);
      await _until(
        () => c.realtimeState.bytesReceived == _frameBytes,
        reason: 'the fresh session wrote its own bytes',
      );
      await _waitOpusFrames(
        opusPath,
        1,
        reason: 'the fresh session wrote its bytes to disk',
      );
      expect(c.localPathsByFileId[fileId], opusPath.path);
      _expectFrames(await opusPath.readAsBytes(), fills: const [0x55]);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('③ a terminal identity recovered from `.bak` is usable, and a healthy '
        'main keeps the normal read path', () async {
      final journaled = await _journalInTemp('anker_bak_terminal_');
      final journal = journaled.journal;
      final tokenA = 1700000000301;
      final fileIdA = 1700000301;
      final pathA = '/exports/$fileIdA.opus';
      final tokenB = 1700000000302;
      final fileIdB = 1700000302;

      final seed = TakeIdentityStore(debugFile: journal);
      await seed.load();
      seed.record(
        _take(
          token: tokenA,
          fileId: fileIdA,
          phase: TakePhase.live,
          exactPath: pathA,
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenA,
          fileId: fileIdA,
          phase: TakePhase.finalized,
          exactPath: pathA,
        ),
      );
      await seed.flush();
      seed.record(
        _take(
          token: tokenB,
          fileId: fileIdB,
          phase: TakePhase.live,
          exactPath: '/exports/$fileIdB.opus',
          updatedSeconds: 10,
        ),
      );
      await seed.flush();
      await seed.close();

      // main = A finalized + B live, `.bak` = A finalized.
      final bakRaw = await _readJson(File('${journal.path}.bak'));
      expect(
        _journalRows(bakRaw).map((row) => row['token']),
        isNot(contains(tokenB)),
        reason: 'the backup is the generation before B started',
      );
      await journal.writeAsString('corrupt', flush: true);

      final recovered = TakeIdentityStore(debugFile: journal);
      addTearDown(recovered.close);
      await recovered.load();

      expect(recovered.loadFailed, isFalse);
      expect(
        recovered.identityForToken(tokenB),
        isNull,
        reason: 'the damaged newer generation cannot be recovered',
      );
      final terminal = recovered.identityForToken(tokenA);
      expect(terminal, isNotNull);
      expect(terminal!.phase, TakePhase.finalized);
      expect(terminal.identityUnproven, isFalse);
      expect(terminal.isTerminal, isTrue);
      expect(terminal.exactPath, pathA);
      expect(recovered.latestResumableAppTake(), isNull);

      // The recovered store is still writable: a new take commits a fresh
      // generation and the next process reads it.
      final tokenC = 1700000000303;
      final fileIdC = 1700000303;
      expect(
        recovered.record(
          _take(
            token: tokenC,
            fileId: fileIdC,
            phase: TakePhase.live,
            exactPath: '/exports/$fileIdC.opus',
            updatedSeconds: 20,
          ),
        ),
        isTrue,
      );
      await recovered.flush();

      final next = TakeIdentityStore(debugFile: journal);
      addTearDown(next.close);
      await next.load();
      expect(next.loadFailed, isFalse);
      expect(next.identityForToken(tokenC)?.phase, TakePhase.live);
      expect(next.latestResumableAppTake()?.token, tokenC);
      expect(next.identityForToken(tokenA)?.phase, TakePhase.finalized);

      final bakAfter = await _readJson(File('${journal.path}.bak'));
      expect(
        _journalRows(bakAfter).any((row) => row['token'] == tokenC),
        isTrue,
        reason: 'after a backup recovery `.bak` is refreshed from the new main',
      );
    });

    test('③ first run and a healthy main keep the normal load path', () async {
      final journaled = await _journalInTemp('anker_bak_healthy_');
      final journal = journaled.journal;
      final token = 1700000000401;
      final fileId = 1700000401;
      final path = '/exports/$fileId.opus';

      final first = TakeIdentityStore(debugFile: journal);
      addTearDown(first.close);
      await first.load();
      expect(first.loadFailed, isFalse);
      expect(first.takes, isEmpty);
      expect(first.latestResumableAppTake(), isNull);
      expect(first.identityForFile(fileId), isNull);
      expect(
        await journal.exists(),
        isFalse,
        reason: 'a first run must not create a journal just by loading',
      );

      first.record(
        _take(
          token: token,
          fileId: fileId,
          phase: TakePhase.live,
          exactPath: path,
        ),
      );
      await first.flush();
      final firstGeneration = await _readJson(journal);
      final liveRow = _journalRows(firstGeneration).single;
      expect(liveRow['phase'], 'live');
      expect(liveRow['identityUnproven'], isNot(true));
      expect(
        await File('${journal.path}.bak').exists(),
        isFalse,
        reason: 'the first write has no previous generation to back up',
      );

      // A healthy main is read as-is: the live take stays resumable, exactly
      // as before the `.bak` provenance marker existed.
      final healthy = TakeIdentityStore(debugFile: journal);
      addTearDown(healthy.close);
      await healthy.load();
      expect(healthy.loadFailed, isFalse);
      final restored = healthy.identityForToken(token);
      expect(restored, isNotNull);
      expect(restored!.phase, TakePhase.live);
      expect(restored.identityUnproven, isFalse);
      expect(restored.canResume, isTrue);
      expect(restored.exactPath, path);
      expect(restored.deviceSerial, _deviceId);
      expect(healthy.latestResumableAppTake()?.token, token);

      // The second write backs the first generation up; a later healthy load
      // still takes the main file, not the older backup.
      healthy.record(
        _take(
          token: token,
          fileId: fileId,
          phase: TakePhase.finalized,
          exactPath: path,
          updatedSeconds: 5,
        ),
      );
      await healthy.flush();
      expect(await File('${journal.path}.bak').exists(), isTrue);
      final bakGeneration = await _readJson(File('${journal.path}.bak'));
      expect(
        _journalRows(bakGeneration).single['phase'],
        'live',
        reason: 'the backup holds the previous (live) generation',
      );

      final restarted = TakeIdentityStore(debugFile: journal);
      addTearDown(restarted.close);
      await restarted.load();
      expect(restarted.loadFailed, isFalse);
      expect(
        restarted.identityForToken(token)!.phase,
        TakePhase.finalized,
        reason: 'a healthy main wins over the older backup',
      );
      expect(restarted.identityForToken(token)!.identityUnproven, isFalse);
      expect(restarted.latestResumableAppTake(), isNull);
    });
  });

  group('append regressions under the epoch/artifact rules', () {
    test(
      '④ an App pause/resume still appends and keeps the same take WAV',
      () async {
        final fileId = _newFileId();
        final converter = _GatedWavConverter()..holdFirst = false;
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final c = _controller(ble, store, wavConverter: converter.call);
        final opusPath = _export(fileId);
        final wavPath = _wavPath(fileId);

        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: const [0, 1],
        );
        await _until(
          () => opusPath.lengthSync() == 2 * _frameBytes,
          reason: 'the take wrote two frames',
        );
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
          reason: 'the App pause is applied',
        );
        await _until(
          () =>
              !c.realtimeState.active &&
              c.realtimeState.finalizeReason == 'recording_paused',
          timeout: const Duration(seconds: 8),
          reason: 'the pause settle finalized the sink',
        );
        await _until(
          () => c.exportedPaths.contains(wavPath),
          reason: 'the paused take WAV is registered',
        );
        expect(_quarantinedFiles(fileId), isEmpty);

        // Explicit resume of the same take: a growing duration is proveable.
        _stageList(
          ble,
          fileId: fileId,
          sizeBytes: 2 * _frameBytes,
          duration: 41,
        );
        await c.resumeRecord();
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          timeout: const Duration(seconds: 8),
          reason: 'the App resume reopens the same file',
        );
        expect(c.realtimeState.resumedSession, isTrue);
        expect(c.realtimeState.takeToken, token);
        expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
        expect(c.realtimeState.quarantinedPath, isNull);
        expect(_quarantinedFiles(fileId), isEmpty);
        expect(
          File(wavPath).existsSync(),
          isTrue,
          reason: 'a resume must not quarantine the same take WAV',
        );

        ble.emitSlice(2, fill: 0x33);
        await _until(
          () => c.realtimeState.bytesReceived == 3 * _frameBytes,
          reason: 'the resumed slice is appended',
        );
        await _waitOpusFrames(
          opusPath,
          3,
          reason: 'the resumed slice reached disk',
        );
        _expectFrames(
          await opusPath.readAsBytes(),
          fills: const [0x11, 0x11, 0x33],
        );

        await c.stopRecord();
        ble.emitStatus(0);
        await _until(() => !c.recording);
        ble.emitFileDone();
        await _until(
          () =>
              !c.realtimeState.active &&
              c.realtimeState.finalizeReason == 'done',
          reason: 'the resumed take finalized',
        );
        await _until(
          () =>
              converter.inputBytes.length == 2 &&
              converter.inputBytes.last == 3 * _frameBytes,
          reason:
              'the final conversion regenerated the WAV from appended bytes',
        );

        expect(converter.calls, hasLength(2));
        expect(converter.inputBytes, [2 * _frameBytes, 3 * _frameBytes]);
        expect(
          _quarantinedFiles(fileId),
          isEmpty,
          reason: 'the same take never quarantines its own WAV',
        );
        final wav = await File(wavPath).readAsBytes();
        expect(_hasPrefix(wav, 'WAV-B:'), isTrue);
        _expectFrames(
          wav.sublist(utf8.encode('WAV-B:').length),
          fills: const [0x11, 0x11, 0x33],
        );
        expect(c.pendingDeviceDeleteCount, 0);
      },
      timeout: const Timeout(Duration(seconds: 45)),
    );

    test(
      '④ a device liveObserved pause/continue appends; a real stop makes the '
      'next same-id take fresh',
      () async {
        final fileId = _newFileId();
        final converter = _GatedWavConverter()..holdFirst = false;
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final c = _controller(ble, store, wavConverter: converter.call);
        final opusPath = _export(fileId);
        final wavPath = _wavPath(fileId);

        // Device key starts the take; the App never sent `0x18/82 01`.
        ble.emitRecordStatus(fileId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          reason: 'the device take is live',
        );
        final token = c.realtimeState.takeToken!;
        expect(token, lessThan(0));
        ble.emitSlice(0);
        ble.emitSlice(1);
        await _until(
          () => c.realtimeState.bytesReceived == 2 * _frameBytes,
          reason: 'the device take wrote two frames',
        );
        await _reportList(
          c,
          ble,
          fileId: fileId,
          sizeBytes: 2 * _frameBytes,
          duration: 40,
        );

        // Long device-key pause: claim confirmation plus the sink settle.
        ble.emitStatus(2);
        await _until(
          () => c.recordingPaused,
          timeout: const Duration(seconds: 8),
          reason: 'the device pause is confirmed',
        );
        await _until(
          () =>
              !c.realtimeState.active &&
              c.realtimeState.finalizeReason == 'recording_paused',
          timeout: const Duration(seconds: 8),
          reason: 'the pause settle finalized the sink',
        );
        final paused = store.identityForToken(token)!;
        expect(paused.phase, TakePhase.paused);
        expect(paused.liveObserved, isTrue);
        expect(paused.identityUnproven, isFalse);
        await _until(
          () => c.exportedPaths.contains(wavPath),
          reason: 'the paused device take WAV is registered',
        );
        expect(_quarantinedFiles(fileId), isEmpty);

        // Continue: 1A06 names the same current transport file, and the journal
        // live edge proves it is this take. The old export is appended.
        ble.emitRecordStatus(fileId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          timeout: const Duration(seconds: 8),
          reason: 'the device take continues',
        );
        expect(c.realtimeState.resumedSession, isTrue);
        expect(c.realtimeState.takeToken, token);
        expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
        expect(c.realtimeState.quarantinedPath, isNull);
        expect(_quarantinedFiles(fileId), isEmpty);
        expect(File(wavPath).existsSync(), isTrue);

        ble.emitSlice(2, fill: 0x33);
        await _until(
          () => c.realtimeState.bytesReceived == 3 * _frameBytes,
          reason: 'the continued slice is appended',
        );
        await _waitOpusFrames(
          opusPath,
          3,
          reason: 'the continued slice reached disk',
        );
        _expectFrames(
          await opusPath.readAsBytes(),
          fills: const [0x11, 0x11, 0x33],
        );

        // A real stop ends the take; its own WAV is regenerated, not moved.
        ble.emitStatus(0);
        await _until(() => !c.recording, reason: 'the device stop landed');
        ble.emitFileDone();
        await _until(
          () =>
              !c.realtimeState.active &&
              c.realtimeState.finalizeReason == 'done',
          reason: 'the device take finalized',
        );
        await _until(
          () =>
              converter.inputBytes.length == 2 &&
              converter.inputBytes.last == 3 * _frameBytes,
          reason: 'the stopped take regenerated its WAV',
        );
        expect(_quarantinedFiles(fileId), isEmpty);
        expect(File(wavPath).existsSync(), isTrue);
        final stopped = store.identityForToken(token)!;
        expect(stopped.isTerminal, isTrue);
        expect(ble.deleteFrames, isEmpty);
        expect(c.pendingDeviceDeleteCount, 0);

        // A brand-new device take reuses the id: terminal identity -> fresh,
        // and every same-id export is quarantined before new bytes are written.
        ble.emitRecordStatus(fileId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          timeout: const Duration(seconds: 8),
          reason: 'the new device take is live',
        );
        expect(c.realtimeState.resumedSession, isFalse);
        expect(c.realtimeState.bytesReceived, 0);
        expect(c.realtimeState.quarantinedPath, isNotNull);
        final opusQuarantine = _quarantinedFiles(fileId, suffix: '.opus');
        expect(opusQuarantine, hasLength(1));
        expect(await opusQuarantine.single.length(), 3 * _frameBytes);
        final wavQuarantine = _quarantinedFiles(fileId, suffix: '.wav');
        expect(wavQuarantine, hasLength(1));
        expect(
          await wavQuarantine.single.length(),
          utf8.encode('WAV-B:').length + 3 * _frameBytes,
        );
        expect(await opusPath.length(), 0);
        expect(File(wavPath).existsSync(), isFalse);

        ble.emitSlice(0, fill: 0x55);
        await _until(
          () => c.realtimeState.bytesReceived == _frameBytes,
          reason: 'the new take wrote its own first frame',
        );
        await _waitOpusFrames(
          opusPath,
          1,
          reason: 'the new take wrote its first frame to disk',
        );
        _expectFrames(await opusPath.readAsBytes(), fills: const [0x55]);
        expect(c.pendingDeviceDeleteCount, 0);
      },
      timeout: const Timeout(Duration(seconds: 45)),
    );
  });
}
