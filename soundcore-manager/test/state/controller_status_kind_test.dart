// Controller `statusKind` classification: catalog-backed messages expose the
// kind declared on their `UserMessage`; legacy directly assigned strings are
// classified without comparing the current locale's copy.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/app_test_root.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUpAll(() async {
    _root = await installAppTestRoot('controller_status_kind_');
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

  RecorderController makeController() {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    return c;
  }

  test('legacy status strings map to every semantic kind', () {
    final c = makeController();
    final cases = <String, StatusKind?>{
      '正在准备设备': StatusKind.preparingDevice,
      '正在准备设备…': StatusKind.preparingDevice,
      '正在播放': StatusKind.playing,
      '正在播放 · 60.0s': StatusKind.playing,
      '正在准备播放…': StatusKind.preparingPlayback,
      '正在获取录音列表…': StatusKind.listingFiles,
      '录音中': StatusKind.recording,
      '录音中 · 文件 1783917051': StatusKind.recording,
      '录音中 · ': StatusKind.recording,
      '录音中文字': null,
      '正在连接…': null,
      '已连接': null,
      '正在同步时钟…': null,
      '': null,
    };
    for (final entry in cases.entries) {
      c.statusMessage = entry.key;
      expect(
        c.statusKind,
        entry.value,
        reason: '"${entry.key}"',
      );
    }

    c.statusMessage = null;
    expect(c.statusKind, isNull);
    expect(c.statusMessage, isNull);
  });

  test('catalog statuses set the declared kind and survive locale switches',
      () async {
    final c = makeController()
      ..recording = true
      ..errorMessage = 'stale error';

    await c.requestRecordingFromShortcut();

    expect(c.statusMessage, zh.statusRecording);
    expect(c.statusKind, StatusKind.recording);
    expect(c.statusMessage, M.recording.text(zh));
    expect(c.errorMessage, isNull);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.statusMessage, en.statusRecording);
    expect(c.statusMessage, 'Recording');
    expect(c.statusMessage, isNot(zh.statusRecording));
    expect(
      c.statusKind,
      StatusKind.recording,
      reason: 'the semantic kind must not depend on the displayed locale',
    );
  });

  test('status kinds are not derived from the current locale text', () async {
    final c = makeController()
      ..recording = true;
    AppL10n.apply(const Locale('en'));
    c.retranslate();

    await c.requestRecordingFromShortcut();
    expect(c.statusMessage, en.statusRecording);
    expect(c.statusMessage, isNot('录音中'));
    expect(c.statusKind, StatusKind.recording);

    // An English legacy string is not forced into a Chinese prefix rule.
    c.statusMessage = 'Recording';
    expect(c.statusKind, isNull);

    // A Chinese legacy string still classifies while the UI is English.
    c.statusMessage = '正在播放 · 10.0s';
    expect(c.statusKind, StatusKind.playing);
  });

  test('a non-status message clears the kind and error does not change it', () {
    final c = makeController()
      ..statusMessage = '录音中';
    expect(c.statusKind, StatusKind.recording);

    c.errorMessage = 'something failed';
    expect(c.statusKind, StatusKind.recording);

    c.statusMessage = '当前没有录音';
    expect(c.statusKind, isNull);
    expect(c.errorMessage, 'something failed');
  });

  test('a catalog message without a statusKind exposes null kind', () async {
    final c = makeController();
    expect(M.syncingClock.statusKind, isNull);
    expect(M.saved.statusKind, isNull);
    expect(M.enablingFindMy.statusKind, isNull);
    expect(M.disablingFindMy.statusKind, isNull);

    // `pauseRecord` with no open take publishes legacy copy with no kind.
    await c.pauseRecord();
    expect(c.statusMessage, '当前没有录音');
    expect(c.statusKind, isNull);
  });
}
