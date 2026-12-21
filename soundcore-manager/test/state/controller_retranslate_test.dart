// `RecorderController.retranslate()` re-renders catalog-backed status/error
// text for the active locale, leaves directly assigned legacy copy untouched,
// never touches the device, and always notifies once so the menu-bar snapshot
// is re-sent even when there is no status/error source in flight.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

class _FakeBle extends FakeBleServiceBase {
  _FakeBle({super.connectedFlag = false});

  final List<List<int>> writes = <List<int>>[];
  Completer<void>? hangNextWrite;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    final gate = hangNextWrite;
    if (gate != null) {
      hangNextWrite = null;
      await gate.future;
    }
  }
}

late AppTestRoot _root;
final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

Directory _makeDir(String name) {
  final dir = Directory(p.join(_root.root.path, name));
  dir.createSync(recursive: true);
  return dir;
}

void _chmod(String path, String mode) {
  final result = Process.runSync('chmod', [mode, path]);
  expect(result.exitCode, 0, reason: 'chmod $mode $path failed');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('controller_retranslate_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    installNotificationIsolation();
    AppL10n.apply(const Locale('zh'));
  });

  tearDown(() {
    clearNotificationIsolation();
    AppL10n.apply(const Locale('zh'));
  });

  RecorderController makeController(_FakeBle ble) {
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
    );
    addTearDown(c.dispose);
    return c;
  }

  test('idle retranslate still notifies once with no message sources', () {
    final c = makeController(_FakeBle());
    expect(c.statusMessage, isNull);
    expect(c.errorMessage, isNull);
    expect(c.statusKind, isNull);

    var notifies = 0;
    c.addListener(() => notifies++);

    AppL10n.apply(const Locale('en'));
    c.retranslate();

    expect(
      notifies,
      1,
      reason: 'the menu-bar snapshot is a read-time projection and needs this '
          'notification to resend itself in the new locale',
    );
    expect(c.statusMessage, isNull);
    expect(c.errorMessage, isNull);
    expect(c.statusKind, isNull);
  });

  test('a catalog-backed error re-renders zh to en and back', () async {
    final ble = _FakeBle();
    final c = makeController(ble);

    await c.syncTime();
    expect(c.errorMessage, zh.menuStateDisconnected);
    expect(c.errorMessage, M.notConnected.text(zh));
    expect(c.statusMessage, isNull);

    var notifies = 0;
    c.addListener(() => notifies++);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.errorMessage, en.menuStateDisconnected);
    expect(c.errorMessage, M.notConnected.text(en));
    expect(c.errorMessage, isNot(zh.menuStateDisconnected));
    expect(notifies, 1);

    AppL10n.apply(const Locale('zh'));
    c.retranslate();
    expect(c.errorMessage, zh.menuStateDisconnected);
    expect(notifies, 2);
    expect(ble.writes, isEmpty, reason: 'retranslate must not send commands');
  });

  test('a catalog-backed status re-renders and preserves its statusKind',
      () async {
    final ble = _FakeBle(connectedFlag: true);
    final gate = Completer<void>();
    ble.hangNextWrite = gate;
    final c = makeController(ble);

    final pending = c.syncTime();
    await _until(() => ble.writes.length == 1, reason: 'syncTime write');
    expect(c.statusMessage, zh.statusSyncingClock);
    expect(c.statusMessage, M.syncingClock.text(zh));
    expect(c.errorMessage, isNull);

    var notifies = 0;
    c.addListener(() => notifies++);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.statusMessage, en.statusSyncingClock);
    expect(c.statusMessage, isNot(zh.statusSyncingClock));
    expect(c.statusKind, isNull);
    expect(notifies, 1);

    gate.complete();
    await pending;
    expect(c.recording, isFalse);
    expect(c.recordingPaused, isFalse);
    expect(ble.writes, hasLength(1));
  });

  test('directly assigned legacy copy keeps its text across retranslate', () {
    final c = makeController(_FakeBle());
    c
      ..statusMessage = 'sentinel-status'
      ..errorMessage = 'sentinel-error';
    expect(c.statusKind, isNull);

    var notifies = 0;
    c.addListener(() => notifies++);

    AppL10n.apply(const Locale('en'));
    c.retranslate();

    expect(c.statusMessage, 'sentinel-status');
    expect(c.errorMessage, 'sentinel-error');
    expect(notifies, 1);

    // A legacy string that happens to look like a catalog label still keeps
    // its text; only its semantic kind is classified.
    c.statusMessage = '正在播放 · 60.0s';
    expect(c.statusKind, StatusKind.playing);
    AppL10n.apply(const Locale('zh'));
    c.retranslate();
    expect(c.statusMessage, '正在播放 · 60.0s');
    expect(c.statusKind, StatusKind.playing);
  });

  test('recording status and error both re-render while statusKind stays '
      'recording and the BLE link sees zero writes', () async {
    final ble = _FakeBle();
    final c = makeController(ble)
      ..recording = true;

    await c.requestRecordingFromShortcut();
    await c.syncTime();

    expect(c.statusMessage, zh.statusRecording);
    expect(c.statusMessage, M.recording.text(zh));
    expect(c.statusKind, StatusKind.recording);
    expect(c.errorMessage, zh.menuStateDisconnected);
    expect(c.errorMessage, M.notConnected.text(zh));
    expect(ble.writes, isEmpty);

    var notifies = 0;
    c.addListener(() => notifies++);

    AppL10n.apply(const Locale('en'));
    c.retranslate();

    expect(c.statusMessage, en.statusRecording);
    expect(c.statusMessage, M.recording.text(en));
    expect(c.statusMessage, isNot(zh.statusRecording));
    expect(c.errorMessage, en.menuStateDisconnected);
    expect(c.errorMessage, M.notConnected.text(en));
    expect(c.errorMessage, isNot(zh.menuStateDisconnected));
    expect(c.statusKind, StatusKind.recording);
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(notifies, 1);
    expect(ble.writes, isEmpty);

    AppL10n.apply(const Locale('zh'));
    c.retranslate();

    expect(c.statusMessage, zh.statusRecording);
    expect(c.errorMessage, zh.menuStateDisconnected);
    expect(c.statusKind, StatusKind.recording);
    expect(notifies, 2);
    expect(ble.writes, isEmpty, reason: 'retranslate must not touch the wire');
  });

  test('paused status re-renders across locales while a directly assigned '
      'error sentinel stays put and no extra BLE write occurs', () async {
    final ble = _FakeBle(connectedFlag: true);
    final c = makeController(ble)
      ..recording = true;

    await c.pauseRecord();
    expect(ble.writes, hasLength(1), reason: 'only the pause command is sent');
    expect(c.statusMessage, zh.commonPaused);
    expect(c.statusMessage, M.paused.text(zh));
    expect(c.statusKind, isNull);
    expect(c.errorMessage, isNull);

    c.errorMessage = 'sentinel-error';
    var notifies = 0;
    c.addListener(() => notifies++);

    AppL10n.apply(const Locale('en'));
    c.retranslate();

    expect(c.statusMessage, en.commonPaused);
    expect(c.statusMessage, M.paused.text(en));
    expect(c.statusMessage, isNot(zh.commonPaused));
    expect(c.statusKind, isNull);
    expect(c.errorMessage, 'sentinel-error');
    expect(notifies, 1);
    expect(ble.writes, hasLength(1));

    AppL10n.apply(const Locale('zh'));
    c.retranslate();

    expect(c.statusMessage, zh.commonPaused);
    expect(c.statusKind, isNull);
    expect(c.errorMessage, 'sentinel-error');
    expect(notifies, 2);
    expect(ble.writes, hasLength(1));
  });

  test('a disposed controller is a silent no-op', () {
    final c = RecorderController(loadPersistedState: false, ble: _FakeBle());
    var notifies = 0;
    c.addListener(() => notifies++);
    c.dispose();

    AppL10n.apply(const Locale('en'));
    expect(() => c.retranslate(), returnsNormally);
    expect(notifies, 0);
  });

  test('blocked transfer errors stay catalog-backed across retranslate',
      () async {
    final dir = _makeDir('retranslate_blocked');
    final path = p.join(dir.path, '1783931101.opus');
    File(path).writeAsBytesSync(const [1, 2, 3]);
    final ble = _FakeBle();
    final c = makeController(ble)
      ..exportProgress = const ExportProgress(
        phase: ExportPhase.transferring,
        totalFiles: 1,
      );

    await expectLater(
      c.renameLocalExport(path, 'New'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          zh.errorTransferBusyRetry,
        ),
      ),
    );
    expect(c.errorMessage, zh.errorTransferBusyRetry);
    expect(c.errorMessage, M.transferBusyRetry.text(zh));

    var notifies = 0;
    c.addListener(() => notifies++);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.errorMessage, en.errorTransferBusyRetry);
    expect(c.errorMessage, M.transferBusyRetry.text(en));
    expect(c.errorMessage, isNot(zh.errorTransferBusyRetry));
    expect(_cjk.hasMatch(c.errorMessage!), isFalse);
    expect(notifies, 1);

    final deleted = await c.deleteLocalExports([path]);
    expect(deleted.deleted, 0);
    expect(
      deleted.failed.single,
      en.errorFileFailureLine(p.basename(path), en.errorTransferBusyRetry),
    );
    expect(c.errorMessage, en.errorTransferBusyRetry);

    final renamed = await c.renameLocalExports([
      (path: path, label: 'New'),
    ]);
    expect(renamed.renamed, 0);
    expect(renamed.failed.single.reason, en.errorTransferBusyRetry);
    expect(c.errorMessage, en.errorTransferBusyRetry);
    expect(File(path).existsSync(), isTrue);
    expect(File(p.join(dir.path, '1783931101_New.opus')).existsSync(), isFalse);

    final beforeZhRetranslate = notifies;
    AppL10n.apply(const Locale('zh'));
    c.retranslate();
    expect(c.errorMessage, zh.errorTransferBusyRetry);
    expect(notifies, beforeZhRetranslate + 1);
    expect(ble.writes, isEmpty);
  });

  test('delete refusal errors stay catalog-backed across retranslate',
      () async {
    final ble = _FakeBle();
    final c = makeController(ble);
    final dir = _makeDir('retranslate_delete');
    final confirmingPath = p.join(dir.path, '1783931102.opus');
    File(confirmingPath).writeAsBytesSync(const [1, 2]);
    c.seedPendingDeviceDeleteForTesting(
      fileId: 1783931102,
      opusPath: confirmingPath,
      deleteWritten: true,
    );

    final confirming = await c.deleteLocalExports([confirmingPath]);
    expect(confirming.deleted, 0);
    expect(
      confirming.failed.single,
      zh.errorFileFailureLine(
        p.basename(confirmingPath),
        zh.errorDeviceDeleteConfirming,
      ),
    );
    expect(c.errorMessage, zh.errorDeviceDeleteConfirming);
    expect(c.errorMessage, M.deviceDeleteConfirming.text(zh));

    var notifies = 0;
    c.addListener(() => notifies++);
    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.errorMessage, en.errorDeviceDeleteConfirming);
    expect(_cjk.hasMatch(c.errorMessage!), isFalse);
    expect(notifies, 1);

    AppL10n.apply(const Locale('zh'));
    c.retranslate();
    expect(c.errorMessage, zh.errorDeviceDeleteConfirming);
    expect(notifies, 2);

    final missingDir = p.join(_root.root.path, 'retranslate_missing_dir');
    final stale = await c.deleteLocalExports([
      p.join(missingDir, '1783931103.opus'),
    ]);
    expect(stale.deleted, 0);
    expect(
      stale.failed.single,
      zh.errorFileFailureLine('1783931103.opus', zh.errorFileGoneRefresh),
    );
    expect(c.errorMessage, zh.errorFileGoneRefresh);
    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.errorMessage, en.errorFileGoneRefresh);
    expect(c.errorMessage, isNot(zh.errorFileGoneRefresh));
    expect(_cjk.hasMatch(c.errorMessage!), isFalse);

    final lockedDir = _makeDir('retranslate_locked');
    final lockedPath = p.join(lockedDir.path, '1783931104.opus');
    File(lockedPath).writeAsBytesSync(const [1, 2, 3]);
    _chmod(lockedDir.path, '600');
    try {
      AppL10n.apply(const Locale('zh'));
      final locked = await c.deleteLocalExports([lockedPath]);
      expect(locked.deleted, 0);
      expect(
        locked.failed.single,
        zh.errorFileFailureLine(
          p.basename(lockedPath),
          zh.errorLocalDirInaccessible,
        ),
      );
      expect(c.errorMessage, zh.errorLocalDirInaccessible);
      expect(c.errorMessage, M.localDirInaccessible.text(zh));

      AppL10n.apply(const Locale('en'));
      c.retranslate();
      expect(c.errorMessage, en.errorLocalDirInaccessible);
      expect(c.errorMessage, isNot(zh.errorLocalDirInaccessible));
      expect(_cjk.hasMatch(c.errorMessage!), isFalse);
    } finally {
      _chmod(lockedDir.path, '700');
    }
    expect(File(lockedPath).existsSync(), isTrue);
    expect(ble.writes, isEmpty);
  });
}

Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}
