// Settings page copy: the default Chinese render plus the generated English
// copy, both sourced from the generated localizations.
//
// The zh values are asserted byte-for-byte against the documented Chinese
// copy; the en values come from `lookupAppLocalizations(const Locale('en'))`
// instead of hardcoded English strings. Only the settings page chrome,
// diagnostics entry labels and the device-recheck dialog are covered here;
// the ASR, audio-pipeline and startup groups have their own locale suites.

import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;
late File _bridgeLogFile;

Future<void> _settle(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<SettingsControlsController> _pump(
  WidgetTester tester,
  AppLocale locale, {
  SettingsControlsController? controller,
}) async {
  final c = controller ?? SettingsControlsController();
  addTearDown(c.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(key: UniqueKey(), bridgeLogFile: _bridgeLogFile),
    locale: locale,
    size: const Size(720, 6000),
    controller: c,
  );
  await _settle(
    tester,
    () =>
        find
            .byKey(const ValueKey('settings-notify-master'))
            .evaluate()
            .isNotEmpty &&
        find
            .byKey(const ValueKey('settings-monitor-idle-sleep'))
            .evaluate()
            .isNotEmpty &&
        find
            .byKey(const ValueKey('settings-asr-hub'))
            .evaluate()
            .isNotEmpty,
    reason: 'settings controls rendered',
  );
  return c;
}

List<String> _sectionLabels(WidgetTester tester) {
  final list = tester.widget<ListView>(find.byType(ListView));
  final delegate = list.childrenDelegate as SliverChildListDelegate;
  return <String>[
    for (final child in delegate.children)
      if (child is SectionLabel) child.text,
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_screen_locale_');
    _bridgeLogFile = File(p.join(_root.root.path, 'soundcore-bridge.log'));
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
    if (_bridgeLogFile.existsSync()) _bridgeLogFile.deleteSync();
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  testWidgets('zh: settings page keeps the Chinese copy', (tester) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    await _pump(tester, AppLocale.zh);

    expect(find.text(zh.settingsPageTitle), findsOneWidget);
    expect(
      _sectionLabels(tester),
      <String>[
        zh.settingsSectionGeneral,
        zh.settingsSectionTransfer,
        zh.settingsSectionAudioProfile,
        zh.settingsSectionRetention,
        zh.settingsSectionAsr,
        zh.settingsSectionAudioPipeline,
        zh.settingsSectionDiagnostics,
        zh.settingsSectionNotifications,
        zh.settingsSectionStartup,
      ],
    );
    expect(zh.settingsPageTitle, '偏好设置');
    expect(zh.settingsSectionGeneral, '通用');
    expect(zh.settingsSectionAudioProfile, '录音声场');

    for (final text in <String>[
      zh.settingsAutoTransferTitle,
      zh.settingsAutoTransferSubtitleIdle,
      zh.settingsAudioProfileNote,
      zh.settingsAutoDeleteTitle,
      zh.settingsAutoDeleteSubtitle,
      zh.settingsAutoWavTitle,
      zh.settingsAutoWavSubtitle,
      zh.settingsAsrModeOff,
      zh.settingsAsrModeLocal,
      zh.settingsAsrModeCloud,
      zh.settingsAsrOffNote,
      zh.settingsAudioPipelineMicLabel,
      zh.settingsAudioPipelineFormatLabel,
      zh.settingsAudioPipelineFormatValue,
      zh.settingsAudioPipelineTargetLabel,
      zh.bridgeStatusLabel,
      zh.bridgeLogTitle,
      zh.bridgeLogSubtitleMissing,
      zh.bridgeLogCopyTail,
      zh.bridgeLogOpen,
      zh.bridgeMonitorIdleSleepTitle,
      zh.bridgeMonitorIdleSleepSubtitle,
      zh.selfTestTitle,
      zh.settingsDiagnosticsExportAction,
      zh.settingsOpenQuarantineAction,
      zh.settingsDeviceRecheckAction,
      zh.notifyMasterTitle,
      zh.notifyMasterSubtitle,
      zh.startupLaunchAtLoginTitle,
      zh.startupLaunchAtLoginSubtitle,
      zh.startupSilentStartTitle,
      zh.startupSilentStartSubtitle,
      zh.startupHideOnCloseTitle,
      zh.startupHideOnCloseSubtitleOn,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(find.text('soundcore Work'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: settings page renders the generated English copy', (
    tester,
  ) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    await _pump(tester, AppLocale.en);

    expect(find.text(en.settingsPageTitle), findsOneWidget);
    expect(find.text(zh.settingsPageTitle), findsNothing);
    expect(
      _sectionLabels(tester),
      <String>[
        en.settingsSectionGeneral,
        en.settingsSectionTransfer,
        en.settingsSectionAudioProfile,
        en.settingsSectionRetention,
        en.settingsSectionAsr,
        en.settingsSectionAudioPipeline,
        en.settingsSectionDiagnostics,
        en.settingsSectionNotifications,
        en.settingsSectionStartup,
      ],
    );
    for (final text in <String>[
      en.settingsAutoTransferTitle,
      en.settingsAutoTransferSubtitleIdle,
      en.settingsAudioProfileNote,
      en.settingsAutoDeleteTitle,
      en.settingsAutoDeleteSubtitle,
      en.settingsAutoWavTitle,
      en.settingsAutoWavSubtitle,
      en.settingsAsrModeOff,
      en.settingsAsrModeLocal,
      en.settingsAsrModeCloud,
      en.settingsAsrOffNote,
      en.settingsAudioPipelineMicLabel,
      en.settingsAudioPipelineFormatLabel,
      en.settingsAudioPipelineFormatValue,
      en.settingsAudioPipelineTargetLabel,
      en.bridgeStatusLabel,
      en.bridgeLogTitle,
      en.bridgeLogSubtitleMissing,
      en.bridgeLogCopyTail,
      en.bridgeLogOpen,
      en.bridgeMonitorIdleSleepTitle,
      en.bridgeMonitorIdleSleepSubtitle,
      en.selfTestTitle,
      en.settingsDiagnosticsExportAction,
      en.settingsOpenQuarantineAction,
      en.settingsDeviceRecheckAction,
      en.notifyMasterTitle,
      en.notifyMasterSubtitle,
      en.startupLaunchAtLoginTitle,
      en.startupLaunchAtLoginSubtitle,
      en.startupSilentStartTitle,
      en.startupSilentStartSubtitle,
      en.startupHideOnCloseTitle,
      en.startupHideOnCloseSubtitleOn,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    // Off mode hides the auto-transcribe switch and shows only the short note.
    expect(find.text(en.settingsAsrOffNote), findsOneWidget);
    expect(find.text(en.asrSettingsSwitchTitle), findsNothing);
    expect(find.text('soundcore Work'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: bridge log row switches its subtitle when the log exists', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    _bridgeLogFile.writeAsStringSync('bridge log line\n');
    await _pump(tester, AppLocale.en);

    expect(find.text(en.bridgeLogTitle), findsOneWidget);
    expect(find.text(en.bridgeLogSubtitleExists), findsOneWidget);
    expect(find.text(en.bridgeLogSubtitleMissing), findsNothing);
    expect(find.text(en.bridgeLogCopyTail), findsOneWidget);
    expect(find.text(en.bridgeLogOpen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: device recheck dialog and confirm dialog use English copy', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = SettingsControlsController();
    c.exportedPaths = const ['/tmp/1783917053_note.opus'];
    c.deleteStatusById[1783917053] = deleteStatus(
      DeviceDeleteStage.kept,
      DeviceDeleteReason.pausedTake,
    );
    await _pump(tester, AppLocale.en, controller: c);

    final entry = find.byKey(const ValueKey('settings-device-recheck'));
    await tester.ensureVisible(entry);
    await tester.pump();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(en.settingsDeviceRecheckAction),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(en.settingsDeviceRecheckStatusKeptPausedTake),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.text(en.settingsDeviceRecheckRun),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text(en.commonClose)),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('device-recheck-run-1783917053')));
    await tester.pumpAndSettle();
    final confirm = find.ancestor(
      of: find.text(en.settingsDeviceRecheckConfirmTitle),
      matching: find.byType(AlertDialog),
    );
    expect(confirm, findsOneWidget);
    expect(
      find.descendant(
        of: confirm,
        matching: find.text(en.settingsDeviceRecheckConfirmBody),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: confirm, matching: find.text(en.commonCancel)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: confirm,
        matching: find.text(en.settingsDeviceRecheckConfirmDelete),
      ),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: confirm, matching: find.text(en.commonCancel)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text(en.commonClose),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
