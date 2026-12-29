// Controller publication contract for the local batch delete task strip.
//
// A local batch of two or more paths publishes a one-based `running` task at
// start and one per-path progress update at the top of each unlink iteration.
// Per-path progress shares one 150 ms leading + trailing notify window with a
// single tail timer; the task stays published until the method returns. A
// single-path delete (row menu, detail page) publishes nothing.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

late Directory _root;
late Directory _exports;
late _FakeBle _ble;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = Directory.systemTemp.createTempSync('anker_local_batch_task_');
    AppPaths.debugRootOverride = _root;
    final appDir = Directory(p.join(_root.path, AppPaths.appDirName))
      ..createSync(recursive: true);
    _exports = Directory(p.join(appDir.path, 'exports'))..createSync();
    AppSettingsStore.debugFileOverride = File(
      p.join(appDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    await _drainStores();
    AppSettingsStore.debugFileOverride = null;
    AppPaths.debugRootOverride = null;
    try {
      if (_root.existsSync()) _root.deleteSync(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    AppL10n.apply(const Locale('zh'));
    RecorderController.debugDeleteBeforeUnlinkGate = null;
    _ble = _FakeBle();
    if (_exports.existsSync()) {
      for (final entity in _exports.listSync()) {
        try {
          entity.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  });

  tearDown(() {
    RecorderController.debugDeleteBeforeUnlinkGate = null;
  });

  test('local batch publishes one-based running per path only for two or more paths', () async {
    final c = _controller();
    final paths = _writeExports(c, const [1791000001, 1791000002, 1791000003]);
    final selected = paths.toSet();
    final snapshots = <BatchTaskSnapshot?>[];
    final firstEntered = Completer<void>();
    final releaseFirst = Completer<void>();
    RecorderController.debugDeleteBeforeUnlinkGate = (path) async {
      // The gate also sees derived candidate names that do not exist on disk;
      // only the selected canonical files should be recorded.
      if (!selected.contains(path)) return;
      snapshots.add(c.batchTask);
      if (!firstEntered.isCompleted) {
        firstEntered.complete();
        await releaseFirst.future;
      }
    };

    final pending = c.deleteLocalExports(paths);

    await firstEntered.future.timeout(const Duration(seconds: 4));
    expect(
      c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
      ),
    );
    releaseFirst.complete();
    final result = await pending;

    expect(result.deleted, 3);
    expect(result.failed, isEmpty);
    expect(snapshots, const <BatchTaskSnapshot>[
      BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
      ),
      BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 3,
      ),
      BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 3,
        total: 3,
      ),
    ]);
    expect(snapshots.map((s) => s!.fraction).toList(), const <double>[
      0.0,
      1 / 3,
      2 / 3,
    ], reason: 'the in-flight item never counts as deleted');
    expect(c.batchTask, isNull);
    expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);
  });

  test('local progress notifies at most once per window and delivers a trailing tick', () async {
    var now = DateTime.utc(2026, 12, 30, 12);
    final c = _controller(clock: () => now);
    final paths = _writeExports(c, const [1791100001, 1791100002, 1791100003]);
    final gates = <Completer<void>>[
      Completer<void>(),
      Completer<void>(),
      Completer<void>(),
    ];
    final selected = paths.toSet();
    var gateCalls = 0;
    RecorderController.debugDeleteBeforeUnlinkGate = (path) async {
      if (!selected.contains(path)) return;
      final index = gateCalls++;
      await gates[index].future;
    };
    var notifies = 0;
    final notifiedSnapshots = <BatchTaskSnapshot?>[];
    Completer<void>? tailWaiter;
    c.addListener(() {
      notifies++;
      notifiedSnapshots.add(c.batchTask);
      final waiter = tailWaiter;
      if (waiter != null && !waiter.isCompleted) {
        tailWaiter = null;
        waiter.complete();
      }
    });

    final resultFuture = c.deleteLocalExports(paths);

    // Path 1 starts at the publisher baseline: its progress is coalesced
    // and the first window's trailing tick is armed.
    await _until(() => gateCalls == 1, reason: 'first unlink gate reached');
    expect(notifies, 1, reason: 'only the initial publish notified so far');
    expect(
      c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
      ),
    );
    expect(c.debugBatchTaskProgressNotifyTimerPending, isTrue);

    final firstTail = Completer<void>();
    tailWaiter = firstTail;
    now = now.add(const Duration(milliseconds: 10));

    // Path 2's progress lands 10 ms after the baseline: still inside the
    // window, so it must not notify on its own.
    gates[0].complete();
    await _until(() => gateCalls == 2, reason: 'second unlink gate reached');
    expect(
      notifies,
      1,
      reason: 'progress for path 2 was coalesced into the window',
    );
    expect(
      c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 3,
      ),
    );

    // The window's trailing tick publishes the latest state exactly once.
    await firstTail.future.timeout(const Duration(seconds: 5));
    expect(notifies, 2);
    expect(
      notifiedSnapshots.last,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 3,
      ),
    );
    expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);

    // Path 3's progress is inside the next window (90 ms after the tail's
    // baseline) and coalesces into that window's trailing tick.
    now = now.add(const Duration(milliseconds: 90));
    gates[1].complete();
    await _until(() => gateCalls == 3, reason: 'third unlink gate reached');
    expect(notifies, 2, reason: 'progress for path 3 is inside the new window');
    expect(
      c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 3,
        total: 3,
      ),
    );
    expect(c.debugBatchTaskProgressNotifyTimerPending, isTrue);

    // Disposing while that tail is pending clears the task and cancels the
    // timer; the in-flight delete then finishes without another notify.
    c.dispose();
    expect(c.batchTask, isNull);
    expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);
    final atDispose = notifies;
    gates[2].complete();
    final result = await resultFuture;
    expect(result.deleted, 3);
    expect(result.failed, isEmpty);
    expect(
      notifies,
      atDispose,
      reason: 'a disposed controller must not notify from the tail',
    );
    expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);
  });

  test('local batch clears its task on refusal success and throw', () async {
    // Refusal: the parent directory is missing, so the precheck refuses the
    // whole batch before anything is published.
    final refusing = _controller();
    final missingDir = p.join(_exports.path, 'missing');
    final missingPaths = <String>[
      p.join(missingDir, '1791200001.opus'),
      p.join(missingDir, '1791200002.opus'),
    ];
    refusing.exportedPaths = List<String>.of(missingPaths);
    final refusalObserved = <BatchTaskSnapshot?>[];
    refusing.addListener(() => refusalObserved.add(refusing.batchTask));
    final refused = await refusing.deleteLocalExports(missingPaths);
    expect(refused.deleted, 0);
    expect(refused.failed, hasLength(2));
    expect(refusing.batchTask, isNull);
    expect(refusalObserved.whereType<BatchTaskSnapshot>(), isEmpty);

    // Success: published while running and cleared before the method returns.
    final succeeding = _controller();
    final paths = _writeExports(succeeding, const [1791200011, 1791200012]);
    final successObserved = <BatchTaskSnapshot?>[];
    succeeding.addListener(() => successObserved.add(succeeding.batchTask));
    final succeeded = await succeeding.deleteLocalExports(paths);
    expect(succeeded.deleted, 2);
    expect(succeeded.failed, isEmpty);
    expect(successObserved.whereType<BatchTaskSnapshot>(), isNotEmpty);
    expect(succeeding.batchTask, isNull);
    expect(
      successObserved.last,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 2,
      ),
      reason:
          'the result notify still carries the task; the silent finally '
          'clear happens before the method returns',
    );
    expect(succeeding.debugBatchTaskProgressNotifyTimerPending, isFalse);

    // Throw after publish: the injected clock fails at the first per-path
    // progress, propagating out of the awaited work; the finally clears it.
    var throwClock = false;
    final throwing = _controller(
      clock: () {
        if (throwClock) throw StateError('clock failed');
        return DateTime.now();
      },
    );
    final throwPaths = _writeExports(throwing, const [1791200021, 1791200022]);
    throwing.addListener(() {
      if (throwing.batchTask != null) throwClock = true;
    });
    await expectLater(
      throwing.deleteLocalExports(throwPaths),
      throwsA(isA<StateError>()),
    );
    expect(throwing.batchTask, isNull);
    expect(throwing.debugBatchTaskProgressNotifyTimerPending, isFalse);
    expect(throwing.exportedPaths, throwPaths);
    for (final path in throwPaths) {
      expect(File(path).existsSync(), isTrue);
    }

    // The failed closure released the delete lock again: a later delete works.
    throwClock = false;
    final after = await throwing.deleteLocalExports(<String>[throwPaths.first]);
    expect(after.deleted, 1);
    expect(after.failed, isEmpty);
    expect(throwing.batchTask, isNull);
  });

  test('single path local delete publishes nothing', () async {
    final c = _controller();
    final paths = _writeExports(c, const [1791300001]);
    final observed = <BatchTaskSnapshot?>[];
    c.addListener(() => observed.add(c.batchTask));

    final result = await c.deleteLocalExports(paths);

    expect(result.deleted, 1);
    expect(result.failed, isEmpty);
    expect(c.batchTask, isNull);
    expect(observed.whereType<BatchTaskSnapshot>(), isEmpty);
    expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);
  });
}

// ── harness ────────────────────────────────────────────────────────────────

RecorderController _controller({DateTime Function()? clock}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: _ble,
    audioProfileSink: (_) async {},
    clock: clock,
  );
  controller
    ..autoRealtime = false
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready;
  addTearDown(controller.dispose);
  return controller;
}

List<String> _writeExports(
  RecorderController c,
  List<int> ids, {
  int bytes = 160,
}) {
  final paths = <String>[];
  for (final id in ids) {
    final path = p.join(_exports.path, '$id.opus');
    File(path).writeAsBytesSync(List<int>.filled(bytes, 0x11), flush: true);
    paths.add(path);
    c.localPathsByFileId[id] = path;
  }
  c.exportedPaths = List<String>.of(paths);
  return paths;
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

Future<void> _drainStores() async {
  for (final pending in <Future<void>>[
    AppSettingsStore.debugDrainPendingWrites(),
    TranscriptStore.debugDrainPendingWrites(),
    ExportProvenanceIndex.debugDrainPendingWrites(),
  ]) {
    try {
      await pending.timeout(const Duration(seconds: 2));
    } catch (_) {}
  }
}

/// Minimal `BleService` stand-in: no platform channel, no device.
class _FakeBle extends BleService {
  final List<List<int>> writes = <List<int>>[];

  @override
  Stream<DecodedPacket> get packets => const Stream<DecodedPacket>.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults =>
      const Stream<List<ScannedDevice>>.empty();

  @override
  Stream<bool> get connectionState => const Stream<bool>.empty();

  @override
  Stream<String> get logs => const Stream<String>.empty();

  @override
  Stream<bool> get adapterOn => const Stream<bool>.empty();

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.of(frame));
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {}
}
