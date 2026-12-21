// WAV cleanup refusal and skip copy follows the active locale: blocked
// states, empty selection, stale candidates and failure lines render in zh
// with legacy bytes and in en from the generated catalog.

import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

final _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

late AppTestRoot _root;
late Directory _exports;
late Directory _settingsDir;

Future<void> _resetLocalState() async {
  if (await _exports.exists()) {
    await _exports.delete(recursive: true);
  }
  await _exports.create(recursive: true);
  for (final path in [
    _root.transcriptsFile.path,
    '${_root.transcriptsFile.path}.tmp',
  ]) {
    final type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type == FileSystemEntityType.file) {
      await File(path).delete();
    }
  }
}

RecorderController _controller() {
  final c = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('wav_cleanup_locale_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'wav_cleanup_locale_settings_',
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
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    AppL10n.apply(const Locale('zh'));
    _exports = _root.exportsDir;
    await _resetLocalState();
  });

  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('zh cleanup refusals and skip lines keep the legacy copy', () async {
    const fileId = 3501;
    final pair = writeWavPair(_exports, fileId, frames: 2);
    final c = _controller();
    await c.refreshLocalFiles();

    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, hasLength(1));
    expect(c.storageSummary.wavLabel, 'WAV 1 · 可清理约 3.8 KB');

    c.exportProgress = ExportProgress(
      phase: ExportPhase.transferring,
      totalFiles: 1,
    );
    final blocked = await c.executeWavCleanup(plan);
    expect(blocked.refusedReason, '当前有导出/下载任务，请稍后重试');
    expect(c.errorMessage, '当前有导出/下载任务，请稍后重试');
    c.exportProgress = ExportProgress();

    // The candidate's opus changes size after the dry-run: the re-check
    // reports the localized changed-while-checking skip line and keeps files.
    File(pair.opusPath).writeAsBytesSync(
      <int>[...File(pair.opusPath).readAsBytesSync(), 0],
    );
    final stale = await c.executeWavCleanup(plan);
    expect(stale.deleted, 0);
    expect(
      stale.failed.single,
      zh.errorFileFailureLine(p.basename(pair.wavPath), zh.wavCleanupStateSkipChanged),
    );
    expect(File(pair.wavPath).existsSync(), isTrue);

    final emptySelection = await c.executeWavCleanup(
      plan,
      selectedWavFileIds: const <int>{},
    );
    expect(emptySelection.refusedReason, '没有选择要清理的 WAV');
    final emptyPlan = await c.executeWavCleanup(const WavCleanupPlan());
    expect(emptyPlan.refusedReason, '没有可清理的 WAV');
  });

  test('en cleanup refusals and skip lines use generated copy', () async {
    const fileId = 3502;
    final pair = writeWavPair(_exports, fileId, frames: 2);
    final c = _controller();
    await c.refreshLocalFiles();
    final plan = await c.prepareWavCleanup();
    expect(plan.candidates, hasLength(1));

    AppL10n.apply(const Locale('en'));
    expect(
      c.storageSummary.wavLabel,
      en.storageWavSummary(1, StorageSummary.formatBytes(File(pair.wavPath).lengthSync())),
    );
    expect(_cjk.hasMatch(c.storageSummary.wavLabel), isFalse);

    c.exportProgress = ExportProgress(
      phase: ExportPhase.transferring,
      totalFiles: 1,
    );
    final blocked = await c.executeWavCleanup(plan);
    expect(blocked.refusedReason, en.errorTransferBusyRetry);
    expect(blocked.refusedReason, isNot('当前有导出/下载任务，请稍后重试'));
    expect(c.errorMessage, en.errorTransferBusyRetry);
    expect(_cjk.hasMatch(blocked.refusedReason!), isFalse);
    c.exportProgress = ExportProgress();

    File(pair.opusPath).writeAsBytesSync(
      <int>[...File(pair.opusPath).readAsBytesSync(), 0],
    );
    final stale = await c.executeWavCleanup(plan);
    expect(stale.deleted, 0);
    final expectedLine = en.errorFileFailureLine(
      p.basename(pair.wavPath),
      en.wavCleanupStateSkipChanged,
    );
    expect(stale.failed.single, expectedLine);
    expect(_cjk.hasMatch(stale.failed.single), isFalse);
    expect(File(pair.wavPath).existsSync(), isTrue);

    final emptySelection = await c.executeWavCleanup(
      plan,
      selectedWavFileIds: const <int>{},
    );
    expect(emptySelection.refusedReason, en.errorWavCleanupNothingSelected);
    final emptyPlan = await c.executeWavCleanup(const WavCleanupPlan());
    expect(emptyPlan.refusedReason, en.wavCleanupNothingToClean);
    expect(_cjk.hasMatch(emptyPlan.refusedReason!), isFalse);
  });

  test('blocked plan copy follows the locale and persists across retranslate',
      () async {
    writeWavPair(_exports, 3503, frames: 2);
    final c = _controller();
    await c.refreshLocalFiles();

    c.recording = true;
    final zhPlan = await c.prepareWavCleanup();
    expect(zhPlan.blockedReason, '录音正在使用，请结束后再清理');
    expect(
      zhPlan.skips.any((skip) => skip.reason == WavCleanupSkipReason.blocked),
      isTrue,
    );
    final zhOutcome = await c.executeWavCleanup(zhPlan);
    expect(zhOutcome.refusedReason, zh.wavCleanupStateRecordingInUse);
    expect(c.errorMessage, zh.wavCleanupStateRecordingInUse);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.errorMessage, en.wavCleanupStateRecordingInUse);
    expect(c.errorMessage, isNot(zh.wavCleanupStateRecordingInUse));
    expect(_cjk.hasMatch(c.errorMessage!), isFalse);

    final enPlan = await c.prepareWavCleanup();
    expect(enPlan.blockedReason, en.wavCleanupStateRecordingInUse);
    expect(_cjk.hasMatch(enPlan.blockedReason!), isFalse);
  });
}
