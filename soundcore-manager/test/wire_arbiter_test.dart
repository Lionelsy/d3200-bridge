// Wire-arbiter gate.
//
// The shared `WireArbiter` is the only serialisation point for BLE writes. Its
// contract is what keeps a live `1A/07` from overtaking a `1A/11` (or the
// reverse): strict FIFO, one platform write in flight, caller guards evaluated
// at the head, and deadlines owned by the arbiter.
//
// Everything here is offline and deterministic:
//   * `_GateBle` replaces `BleService`; no device, socket or port.
//   * Platform writes are held by `Completer`s, not by real latency.
//   * The controller-level test only uses the public controller API and the
//     same temp settings / documents setup as the other wire-arbiter tests.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/ble/wire_arbiter.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

late Directory _root;
late Directory _settingsDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _settingsDir = await Directory.systemTemp.createTemp('wire_arbiter_settings_');
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    _root = await Directory.systemTemp.createTemp('wire_arbiter_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => _root.path,
        );
  });

  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await _root.delete(recursive: true);
    } catch (_) {}
  });

  // ── strict FIFO ───────────────────────────────────────────────────────
  test('strict FIFO: a later control frame never overtakes an in-flight '
      'streaming frame', () async {
    final written = <int>[];
    final release = Completer<void>();
    final arbiter = WireArbiter((frame) async {
      written.add(frame[0]);
      if (frame[0] == 0x07) await release.future;
    });

    final streaming = arbiter.write(const [0x07]);
    final control = arbiter.write(const [0x11]);
    await Future<void>.delayed(Duration.zero);
    expect(written, [0x07], reason: 'the 1A/07 is on the wire');
    expect(
      written,
      isNot(contains(0x11)),
      reason: '1A/11 is queued behind the in-flight 1A/07',
    );
    expect(arbiter.pendingCount, 2);

    release.complete();
    await Future.wait([streaming, control]);
    expect(written, [0x07, 0x11], reason: 'queue order is wire order');
    expect(arbiter.pendingCount, 0);
  });

  test('a queued frame is tombstoned by stillValid with WireWriteCancelled',
      () async {
    final written = <int>[];
    final release = Completer<void>();
    final arbiter = WireArbiter((frame) async {
      written.add(frame[0]);
      if (frame[0] == 0x07) await release.future;
    });

    var valid = true;
    final first = arbiter.write(const [0x07]);
    final second = arbiter.write(
      const [0x11],
      stillValid: () => valid,
    );
    await Future<void>.delayed(Duration.zero);
    valid = false;
    release.complete();
    await first;
    await expectLater(second, throwsA(isA<WireWriteCancelled>()));
    expect(
      written,
      [0x07],
      reason: 'a tombstoned frame must never reach the platform write',
    );
    expect(arbiter.pendingCount, 0);
  });

  test('the guard is re-evaluated when the job becomes head', () async {
    final written = <int>[];
    final release = Completer<void>();
    final arbiter = WireArbiter((frame) async {
      written.add(frame[0]);
      if (frame[0] == 0x07) await release.future;
    });

    var valid = false;
    final first = arbiter.write(const [0x07]);
    final second = arbiter.write(const [0x11], stillValid: () => valid);
    // Still invalid while queued: nothing to decide yet.
    await Future<void>.delayed(Duration.zero);
    valid = true;
    release.complete();
    await Future.wait([first, second]);
    expect(written, [0x07, 0x11]);
  });

  // ── deadlines ─────────────────────────────────────────────────────────
  test('an interactive deadline removes a queued frame and fails the wire',
      () async {
    final written = <int>[];
    final release = Completer<void>();
    var fatal = 0;
    final arbiter = WireArbiter(
      (frame) async {
        written.add(frame[0]);
        if (frame[0] == 0x07) await release.future;
      },
      onFatal: () async {
        fatal++;
      },
      interactiveTimeout: const Duration(milliseconds: 40),
      transportTimeout: const Duration(seconds: 5),
      streamingTimeout: const Duration(seconds: 10),
    );

    final streaming = arbiter.write(const [0x07], wireClass: WireClass.streaming);
    final interactive = arbiter.write(
      const [0x82],
      wireClass: WireClass.interactive,
    );
    // Attach both error handlers before the deadline fires: the queued frame's
    // timeout fails the in-flight frame in the same callback.
    final streamingFails = expectLater(streaming, throwsA(isA<TimeoutException>()));
    final interactiveFails = expectLater(
      interactive,
      throwsA(isA<TimeoutException>()),
    );
    await Future.wait([streamingFails, interactiveFails]);
    // The queued interactive frame was removed: releasing the wire must not
    // make it appear later.
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(written, [0x07], reason: 'the expired queued frame is never written');
    expect(fatal, 1, reason: 'interactive deadline tears the wire down');
    expect(arbiter.pendingCount, 0);
  });

  test('a background write bails out while the wire is busy', () async {
    final written = <int>[];
    final release = Completer<void>();
    final arbiter = WireArbiter((frame) async {
      written.add(frame[0]);
      await release.future;
    });

    unawaited(arbiter.write(const [0x07], wireClass: WireClass.streaming));
    final background = await arbiter.tryBackground(const [0x01]);
    expect(background, isFalse, reason: 'busy wire, background writes yield');
    expect(written, [0x07]);
    release.complete();
  });

  // ── failAll / late completion ────────────────────────────────────────
  test('failAll abandons the queue and ignores a late platform completion',
      () async {
    final written = <int>[];
    final release = Completer<void>();
    final arbiter = WireArbiter((frame) async {
      written.add(frame[0]);
      if (frame[0] == 0x07) await release.future;
    });

    final abandoned = arbiter.write(const [0x07]);
    final queued = arbiter.write(const [0x11]);
    final errors = <Object>[];
    unawaited(abandoned.catchError((Object e) {
      errors.add(e);
    }));
    unawaited(queued.catchError((Object e) {
      errors.add(e);
    }));

    arbiter.failAll(StateError('disconnected'));
    await Future<void>.delayed(Duration.zero);
    expect(errors, hasLength(2));
    expect(arbiter.pendingCount, 0);

    // The arbiter stays usable: a fresh frame starts immediately even though
    // the abandoned platform write is still pending.
    final fresh = arbiter.write(const [0x0A]);
    await fresh;
    expect(written, [0x07, 0x0A]);
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(
      arbiter.pendingCount,
      0,
      reason: 'the late completion of the abandoned job must not re-arm it',
    );
  });

  // ── controller-level ordering ────────────────────────────────────────
  test(
    'a gated streaming 1A/07 holds the takeover 1A/11; the live start follows',
    () async {
      final ble = _GateBle();
      final c = _controller(ble);
      addTearDown(c.dispose);
      final x = _newFileId();
      final y = _newFileId();

      ble.blockStartFor(x);
      unawaited(
        c.downloadFileOverBle(
          OfflineFileEntry(
            fileId: x,
            sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
          ),
        ),
      );
      await _until(
        () => ble.startFramesFor(x).isNotEmpty,
        reason: 'the pull 1A/07 is in flight (gated)',
      );

      ble.emitRecordStatus(y);
      // The takeover waits up to 2 s for the abandoned pull, then submits its
      // 1A/11 while the gated 1A/07 is still in flight.
      await _pump(2600);
      expect(
        ble.writes.where((f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId)),
        isEmpty,
        reason: '1A/11 must not overtake the in-flight 1A/07',
      );

      ble.releaseStartFor(x);
      await _until(
        () => ble.writes
            .where((f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId))
            .isNotEmpty,
        timeout: const Duration(seconds: 6),
        reason: 'the released 1A/07 is followed by 1A/11',
      );
      await _until(
        () => ble.startFramesFor(y).isNotEmpty,
        timeout: const Duration(seconds: 10),
        reason: 'the live 1A/07 follows the 1A/11 and drain',
      );

      final pullIndex = ble.writes.indexWhere(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == x,
      );
      final stopIndex = ble.writes.indexWhere(
        (f) => _isCmd(f, RxCmd.transportType, _stopBtTransportId),
      );
      final liveIndex = ble.writes.indexWhere(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == y,
      );
      expect(pullIndex, greaterThanOrEqualTo(0));
      expect(stopIndex, greaterThan(pullIndex));
      expect(liveIndex, greaterThan(stopIndex));
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  // ── tombstone vs a newer session ─────────────────────────────────────
  test('a 1A/07 tombstoned by a stop does not prevent a newer session',
      () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final written = <List<int>>[];
    final first = Completer<void>();
    var gated = false;
    final arbiter = WireArbiter((frame) async {
      written.add(List<int>.from(frame));
      if (!gated) {
        gated = true;
        await first.future;
      }
    });
    final fileId = _newFileId();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) => arbiter.write(frame, wireClass: WireClass.streaming),
      writeGuarded: (frame, stillValid) => arbiter.write(
        frame,
        wireClass: WireClass.streaming,
        stillValid: stillValid,
      ),
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      if (!first.isCompleted) first.complete();
      await stream.dispose();
      await packets.close();
    });

    // A's 1A/07 is queued behind an unrelated streaming write.
    unawaited(arbiter.write(const [0x99], wireClass: WireClass.streaming));
    final startA = stream.startForFile(fileId);
    await _pump(60);

    // Stop while A's start is still queued: its guard becomes false and the
    // arbiter tombstones the frame with WireWriteCancelled.
    await stream.stop();
    final startB = stream.startForFile(fileId);
    first.complete();
    await startA;
    await startB;

    final starts = written
        .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId))
        .toList();
    expect(
      starts,
      hasLength(1),
      reason:
          "A's 1A/07 was tombstoned (WireWriteCancelled); only the newer "
          'start reached the wire',
    );
    expect(_frameFileId(starts.single), fileId);
    // B's start reuses the same command id; the newest start opens a session
    // that must stay usable.
    await _until(
      () => stream.state.active && stream.state.fileId == fileId,
      reason: 'the newer session is live',
    );
    packets.add(_slice(0, 0x33));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the newer session accepts its own slice',
    );
    await stream.stop();
  });

  // ── helpers ──────────────────────────────────────────────────────────
}

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

/// `DeviceCommands.stopBtTransport()` — 1A/11 has no `RxCmd` alias.
const int _stopBtTransportId = 0x11;

int _frameFileId(List<int> frame) =>
    frame.length < 17 ? -1 : readU32Le(frame, 13);

DecodedPacket _slice(int seq, int fill) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  for (var i = 14; i < raw.length; i++) {
    raw[i] = i == 14 ? 0xbc : fill;
  }
  return DecodedPacket(
    raw: raw,
    statusByte: 1,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.fileSliceId,
    payload: Uint8List(0),
  );
}

int _idCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _idCounter++;
}

Future<void> _pump([int milliseconds = 0]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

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

RecorderController _controller(_GateBle ble) {
  return RecorderController(
      loadPersistedState: false,
      ble: ble,
      deviceStartProbeTimeout: const Duration(milliseconds: 500),
      deviceDeleteFlushDelay: const Duration(milliseconds: 20),
      deviceDeleteRetryDelays: const [Duration(milliseconds: 40)],
      deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
      fileListQuietWindow: const Duration(milliseconds: 20),
      fileListPageTimeout: const Duration(milliseconds: 300),
      fileListRunTimeout: const Duration(milliseconds: 600),
    )
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready;
}

class _GateBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connections = StreamController<bool>.broadcast();
  final List<List<int>> writes = <List<int>>[];
  final Map<int, Completer<void>> _gates = <int, Completer<void>>{};
  int _rx = 0;
  bool _closed = false;

  @override
  int get rxSeq => _rx;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<bool> get connectionState => _connections.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => true;

  @override
  bool get isConnecting => false;

  void blockStartFor(int fileId) {
    _gates[fileId] = Completer<void>();
  }

  void releaseStartFor(int fileId) {
    final gate = _gates.remove(fileId);
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  List<List<int>> startFramesFor(int fileId) => writes
      .where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == fileId,
      )
      .toList();

  void emitRecordStatus(int fileId) {
    final packet = DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: RxCmd.transportType,
      cmdId: RxCmd.recordStatusId,
      payload: Uint8List.fromList(u32Le(fileId)),
    );
    if (!_closed) _packets.add(packet.withRxSeq(++_rx));
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
    if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
      final gate = _gates[_frameFileId(frame)];
      if (gate != null) await gate.future;
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connections.close();
  }
}
