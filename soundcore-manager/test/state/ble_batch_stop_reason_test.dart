// BLE batch download stops and blocks are chosen by structured reasons, not by
// comparing localized text: a mid-batch disconnect, a live take, and a blocked
// entry point each publish their own catalog message in the active locale
// without writing any frame on the wire.

import 'dart:async';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

class _FakeBle extends FakeBleServiceBase {
  _FakeBle() : super(connectedFlag: true);

  final List<List<int>> writes = <List<int>>[];

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!connectionController.isClosed) connectionController.add(false);
  }
}

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('ble_batch_stop_reason_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installNotificationIsolation();
    AppL10n.apply(const Locale('zh'));
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
    await _root.exportsDir.create(recursive: true);
  });

  tearDown(() {
    clearNotificationIsolation();
    AppL10n.apply(const Locale('zh'));
  });

  RecorderController makeController(_FakeBle ble) {
    final c = RecorderController(loadPersistedState: false, ble: ble)
      ..connected = true
      ..encryptReady = true
      ..autoRealtime = false
      ..phase = AppPhase.ready
      ..files = [
        OfflineFileEntry(fileId: 102, sizeBytes: 20),
        OfflineFileEntry(fileId: 101, sizeBytes: 20),
      ];
    addTearDown(c.dispose);
    return c;
  }

  test('a mid-batch disconnect stops with the disconnected outcome and '
      'retranslates both messages', () async {
    final ble = _FakeBle();
    final c = makeController(ble);

    final work = c.downloadFilesOverBle([102, 101]);
    ble.connectedFlag = false;
    c.connected = false;
    final outcome = await work;

    expect(outcome.downloaded, 0);
    expect(outcome.cancelled, isFalse);
    expect(outcome.remainingIds, [102, 101]);
    expect(outcome.failed, hasLength(1));
    expect(outcome.failed.single.fileId, 102);
    expect(outcome.failed.single.reason, zh.errorConnectionInterrupted);
    expect(c.errorMessage, zh.errorBatchDownloadStoppedDisconnected);
    expect(c.statusMessage, zh.statusBatchDownloadedPartial(0, 2));
    expect(c.bleBatchDownloadActive, isFalse);
    expect(c.batchProgress, isNull);
    expect(ble.writes, isEmpty, reason: 'the stop happens before any 1A/07');

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.errorMessage, en.errorBatchDownloadStoppedDisconnected);
    expect(c.errorMessage, isNot(zh.errorBatchDownloadStoppedDisconnected));
    expect(c.statusMessage, en.statusBatchDownloadedPartial(0, 2));
    expect(ble.writes, isEmpty);
  });

  test('a live take stops the batch with the recording-in-use outcome',
      () async {
    final ble = _FakeBle();
    final c = makeController(ble);

    final work = c.downloadFilesOverBle([102, 101]);
    c.realtimeState = const RealtimeStreamState(active: true);
    final outcome = await work;

    expect(outcome.downloaded, 0);
    expect(outcome.cancelled, isFalse);
    expect(outcome.remainingIds, [102, 101]);
    expect(outcome.failed, hasLength(1));
    expect(outcome.failed.single.fileId, 102);
    expect(outcome.failed.single.reason, zh.errorRecordingInUse);
    expect(c.errorMessage, zh.errorBatchDownloadStoppedRecordingInUse);
    expect(c.statusMessage, zh.statusBatchDownloadedPartial(0, 2));
    expect(c.bleBatchDownloadActive, isFalse);
    expect(ble.writes, isEmpty, reason: 'no pull may start while recording');
  });

  test('blocked batch entry points publish localized reasons without writing',
      () async {
    final ble = _FakeBle();
    final c = makeController(ble)
      ..connected = false
      ..realtimeState = const RealtimeStreamState(active: true);

    final recordingBlocked = await c.downloadFilesOverBle([102]);
    expect(recordingBlocked.downloaded, 0);
    expect(recordingBlocked.remainingIds, [102]);
    expect(recordingBlocked.failed, hasLength(1));
    expect(recordingBlocked.failed.single.reason, zh.libraryBlockedWaitForSave);
    expect(c.errorMessage, zh.libraryBlockedWaitForSave);
    expect(ble.writes, isEmpty);

    c.realtimeState = const RealtimeStreamState();
    ble.connectedFlag = false;
    final notConnected = await c.downloadFilesOverBle([102]);
    expect(notConnected.downloaded, 0);
    expect(notConnected.remainingIds, [102]);
    expect(notConnected.failed, hasLength(1));
    expect(notConnected.failed.single.reason, zh.errorConnectBleFirst);
    expect(c.errorMessage, zh.errorConnectBleFirst);
    expect(ble.writes, isEmpty);

    AppL10n.apply(const Locale('en'));
    c.connected = true;
    ble.connectedFlag = true;
    c.realtimeState = const RealtimeStreamState(active: true);
    final recordingBlockedEn = await c.downloadFilesOverBle([102]);
    expect(
      recordingBlockedEn.failed.single.reason,
      en.libraryBlockedWaitForSave,
    );
    expect(recordingBlockedEn.failed.single.reason, isNot('录音保存后再下载'));
    expect(c.errorMessage, en.libraryBlockedWaitForSave);
    expect(ble.writes, isEmpty);
  });
}
