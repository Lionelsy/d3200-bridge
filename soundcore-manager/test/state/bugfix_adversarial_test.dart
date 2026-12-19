// Independent adversarial regression tests for the four data-loss bugs fixed
// in this round. They are written from the invariants, not from the
// implementation's own tests, and use fakes only: no BLE device, no socket on
// 17890, no production build, no driver or running-app interaction.
//
// Invariants:
//  - An App take keeps milliseconds in `startedAt`; the device truncates the
//      fileId to whole seconds. A fileId in the *same* second must still be
//      bound to the take and deleted exactly once.
//  - A file present in the pre-start inventory is never bound or deleted,
//      even if it sits one second before `startedAt` and its 1A06 is replayed.
//  - A different live file retires the App take: a device-key take that
//      follows can never inherit `appStopRequested` (zero deleteFile).
//  - A file present in the pre-start inventory is never deleted.
//  - A repeat quit while cleanup is in flight must return `.terminateLater`,
//      never `.terminateNow` (which would truncate 0x82 00 / disconnect).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

/// Explicit per-file root for exports.
late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_bugfix_adversarial_');
    // Never read the developer's real ~/Documents/AnkerRecorder settings:
    // `autoDeleteDeviceRecordings` must not decide whether this suite passes.
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_bugfix_adversarial_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  tearDown(() async {
    final dir = await _exportsDir();
    for (final id in _trackedIds) {
      for (final suffix in const ['.opus', '.wav', '.wav.part']) {
        final file = File(p.join(dir.path, '$id$suffix'));
        try {
          if (file.existsSync()) file.deleteSync();
        } catch (_) {}
      }
    }
    _trackedIds.clear();
  });

  test(
    'startedAt 900 ms + fileId in the same second still deletes once',
    () async {
      final startedAt = DateTime(2026, 11, 17, 12, 30, 0, 900);
      // The device stores whole seconds, so the file it creates during this
      // take is stamped 12:30:00 while the App start carries .900.
      final fileId = _idAt(DateTime(2026, 11, 17, 12, 30, 0));
      _track(fileId);
      await _removeExport(fileId);

      final ble = _FakeBle();
      final c = _controller(ble, clock: () => startedAt);

      await _beginTake(c, ble, fileId: fileId);
      c.files = [_entry(fileId, frames: 3)];
      await _finishTake(c, ble);

      await _until(
        () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
        reason: 'same-second file is bound at live active and deleted once',
      );
      expect(ble.deleteFrames.length, 1, reason: 'exactly one delete command');

      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(ble.deleteCount(fileId), 1, reason: 'never deleted twice');
    },
  );

  test(
    'a pre-start file one second before startedAt is never deleted',
    () async {
      final startedAt = DateTime(2026, 11, 17, 12, 40, 0, 900);
      // 12:39:59 is older than the take; it may be a background file and must
      // not become "the App's file". Being in the pre-start inventory is the
      // ownership guard that survives device RTC skew.
      final fileId = _idAt(DateTime(2026, 11, 17, 12, 39, 59));
      _track(fileId);
      await _removeExport(fileId);

      final ble = _FakeBle();
      final c = _controller(ble, clock: () => startedAt);
      c.files = [_entry(fileId, frames: 3)];

      await _beginTake(c, ble, fileId: fileId);
      c.files = [_entry(fileId, frames: 3)];
      await _finishTake(c, ble);

      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(ble.deleteFrames, isEmpty);
      expect(ble.deleteCount(fileId), 0);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test(
    'A active -> B active (1A06 switch) -> B done never deletes',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final aId = _newFutureId();
      final bId = _newFutureId();
      await _removeExport(bId);

      await _beginTake(c, ble, fileId: aId);
      c.files = [_entry(aId, frames: 3)];

      // The device switches to its own new file B. This is the production
      // packet path: 1A06(B) retargets the stream, which finalizes A with
      // `switch`; B's live state must not inherit A's App take.
      ble.emitRecordStatus(bId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == bId,
        reason: 'live stream switched to B',
      );
      await _feed(c, ble, const [0, 1, 2]);
      await _until(
        () => c.realtimeState.bytesReceived == 3 * 160,
        reason: 'B received three slices',
      );
      c.files = [_entry(bId, frames: 3)];

      ble.emitFileDone();
      await _until(
        () =>
            !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
        reason: 'B done final',
      );

      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(ble.deleteFrames, isEmpty);
      expect(ble.deleteCount(bId), 0);
      expect(ble.deleteCount(aId), 0);
      expect(
        c.pendingDeviceDeleteCount,
        0,
        reason: 'B done must not even create a delete candidate',
      );
    },
  );

  test(
    'lost A done -> B active -> App stop -> B done never deletes',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final aId = _newFutureId();
      final bId = _newFutureId();
      final bPath = await _exportPath(bId);
      await _removeExport(bId);

      await _beginTake(c, ble, fileId: aId);
      c.files = [_entry(aId, frames: 3)];

      // A's 1A0A is lost and no final arrives for A, so the token created for
      // the App take is still alive when B becomes the live file. Only the
      // `active` binding rule can retire it in this timing.
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(active: true, fileId: bId, path: bPath),
      );

      // The user ends the take from the App while B is the live file. If the
      // stale token survived, it would now carry `appStopRequested`.
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'App stop confirmed');

      // Everything else about B is deletable: exact local copy, exact
      // manifest bytes, contiguous slices. Only ownership must block it.
      Directory(p.dirname(bPath)).createSync(recursive: true);
      File(bPath).writeAsBytesSync(Uint8List(3 * 160));
      c.files = [_entry(bId, frames: 3)];

      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: false,
          fileId: bId,
          path: bPath,
          bytesReceived: 3 * 160,
          finalizeReason: 'done',
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'the stale App-stop token must not claim device file B',
      );
      expect(ble.deleteCount(bId), 0);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test(
    'a file that existed before the App start is never deleted',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      // Timestamp is after the App start, so only the pre-start inventory
      // snapshot can reject it.
      final fileId = _newFutureId();
      await _removeExport(fileId);

      c.files = [_entry(fileId, frames: 3)];
      await _beginTake(c, ble, fileId: fileId);
      c.files = [_entry(fileId, frames: 3)];
      await _finishTake(c, ble);

      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(ble.deleteFrames, isEmpty);
      expect(ble.deleteCount(fileId), 0);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test(
    'AppDelegate .waiting returns .terminateLater, never .terminateNow',
    () {
      final source = File('macos/Runner/AppDelegate.swift').readAsStringSync();
      // A shared branch is the exact regression: a second Cmd+Q during cleanup
      // would return .terminateNow and truncate 0x82 00 / the BLE disconnect.
      expect(source, isNot(contains('case .waiting, .replied')));

      final begin = source.indexOf('case .waiting:');
      expect(
        begin,
        isNonNegative,
        reason: 'AppDelegate must have a .waiting case',
      );
      final end = source.indexOf('case .replied:', begin + 1);
      expect(
        end,
        isNonNegative,
        reason: '.waiting must be followed by .replied',
      );
      final waiting = source.substring(begin, end);

      // Assert on code, not on comments that mention the enum cases by name.
      final code = _stripLineComments(waiting);
      expect(code, contains('return .terminateLater'));
      expect(code, isNot(contains('.terminateNow')));
      expect(
        code,
        isNot(contains('NSApp.reply(')),
        reason: 'a repeat quit must not send a second AppKit reply',
      );

      final repliedEnd = source.indexOf('case .idle:', end + 1);
      expect(
        repliedEnd,
        isNonNegative,
        reason: '.replied must be followed by .idle',
      );
      final replied = _stripLineComments(source.substring(end, repliedEnd));
      expect(
        replied,
        contains('return .terminateNow'),
        reason: 'the finished phase must let the quit complete',
      );
    },
  );
}

// ── fixtures ──────────────────────────────────────────────────────────────

final List<int> _trackedIds = [];
int _idCounter = 0;

int _idAt(DateTime when) => when.millisecondsSinceEpoch ~/ 1000;

/// A fileId well after "now", so the timestamp gate can only pass on purpose.
int _newFutureId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  final id = seconds + 500 + _idCounter++;
  _track(id);
  return id;
}

void _track(int fileId) {
  if (!_trackedIds.contains(fileId)) _trackedIds.add(fileId);
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

RecorderController _controller(_FakeBle ble, {DateTime Function()? clock}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
    ],
    // The auto-delete confirmation list waits for a quiet window after the
    // write; keep it short so the empty-list generations fit the tests.
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    clock: clock,
  );
  // Keep the controller fully local: no ECDH handshake, no real connection.
  controller.encryptReady = true;
  controller.connected = true;
  addTearDown(controller.dispose);
  return controller;
}

/// App start (probe answers "idle") + 1A06 + three synthetic Opus slices.
Future<void> _beginTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const [0, 1, 2],
}) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  expect(ble.startCalls, 1, reason: 'App start sent after a clean probe');
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'live stream for $fileId',
  );
  await _feed(c, ble, sequences);
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * 160,
    reason: 'bytesReceived == ${sequences.length * 160}',
  );
}

Future<void> _feed(
  RecorderController c,
  _FakeBle ble,
  List<int> sequences,
) async {
  for (final seq in sequences) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
}

/// App stop (0x82 00) -> status 0 -> 1A0A `done` final.
Future<void> _finishTake(RecorderController c, _FakeBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'done final',
  );
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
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

Future<Directory> _exportsDir() async => _testRoot.exportsDir;

Future<String> _exportPath(int fileId) async => _testRoot.exportPath(fileId);

/// A leftover export would turn the take into an append (`resumedSession`),
/// so each test starts from a known-empty path.
Future<void> _removeExport(int fileId) async {
  final path = await _exportPath(fileId);
  for (final suffix in const ['', '.wav', '.wav.part']) {
    final file = File('$path$suffix');
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
  }
}

/// Drops `// ...` comments so a comment naming `.terminateNow` cannot make a
/// source contract pass or fail.
String _stripLineComments(String source) => source
    .split('\n')
    .map((line) {
      final index = line.indexOf('//');
      return index < 0 ? line : line.substring(0, index);
    })
    .join('\n');

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Minimal BleService stand-in: records writes and injects packets.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];

  /// Device-side inventory: a live `1A/06` announces the file, a successful
  /// delete removes it. List generations answer from this map so the
  /// autoRealtime inventory matches the manifest instead of wiping it.
  final Map<int, int> deviceFiles = {};

  /// `null` means "never answer getDeviceInfo" (probe timeout).
  bool? deviceInfoRecording = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        scheduleMicrotask(() => emitDeviceInfo(recording));
      }
      return;
    }
    // Auto-delete is two-phase: ACK the `1A/10` write, then answer the fresh
    // `1B/0E` inventory with the post-delete device state.
    if (frame.length >= 13 && frame[5] == 0x1A && frame[6] == 0x10) {
      final id =
          frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);
      deviceFiles.remove(id);
      scheduleMicrotask(emitDeleteAck);
      return;
    }
    if (frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E) {
      final inventory = Map<int, int>.of(deviceFiles);
      scheduleMicrotask(() => emitListPage(inventory));
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  int get startCalls => _count(DeviceCommands.startRecord());

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();

  int deleteCount(int fileId) => _count(DeviceCommands.deleteFile(fileId));

  int _count(List<int> frame) =>
      writes.where((written) => _sameFrame(written, frame)).length;

  void emitDeviceInfo(bool recording) {
    _packets.add(
      DecodedPacket(
        raw: _deviceInfoRaw(recording),
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  void emitRecordStatus(int fileId) {
    // The device's live file is what its inventory lists; 3 frames here.
    deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x06,
        payload: u32Le(fileId),
      ),
    );
  }

  void emitDeleteAck() {
    if (_packets.isClosed) return;
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }

  void emitListPage(Map<int, int> entries) {
    if (_packets.isClosed) return;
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
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  void emitStatus(int status) {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList([status]),
      ),
    );
  }

  void emitFileDone() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x0A,
        payload: Uint8List(0),
      ),
    );
  }

  /// One 1A08 slice frame: 9-byte prefix + [seq u32][flags][160 B payload].
  /// Payload starts with 0xbc so the stream accepts it without a file key.
  void emitSlice(int seq) {
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    raw[14] = 0xbc;
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x08,
        payload: Uint8List(0),
      ),
    );
  }

  /// Full device-info frame with the recording bit at its Feishu offset.
  Uint8List _deviceInfoRaw(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    return raw;
  }
}
