// Audio-pipeline and connection rows in Settings: identity rows, default-input
// action and toasts, auto-join hotspot row, and the auto-restore guard switch
// in Chinese and English.
//
// The English assertions read `lookupAppLocalizations(const Locale('en'))`;
// device names (`soundcore Work`) and state values come from structured
// fields/enums, never from comparing localized copy.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;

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
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump();
}

Future<SettingsControlsController> _pump(
  WidgetTester tester,
  AppLocale locale,
) async {
  final c = SettingsControlsController();
  addTearDown(c.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(key: UniqueKey(), canAutoJoinProbe: () async => true),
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
            .byKey(const ValueKey('settings-asr-base-url'))
            .evaluate()
            .isNotEmpty &&
        find
            .byKey(const ValueKey('settings-auto-join-softap'))
            .evaluate()
            .isNotEmpty,
    reason: 'settings controls rendered',
  );
  return c;
}

List<String> _snackTexts(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)),
    )
    .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_connection_locale_');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  testWidgets('zh: audio pipeline, identity rows and guard switch keep the '
      'Chinese copy', (tester) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    await _pump(tester, AppLocale.zh);

    for (final text in <String>[
      zh.settingsSectionAudioPipeline,
      zh.settingsAudioPipelineMicLabel,
      zh.settingsAudioPipelineFormatLabel,
      zh.settingsAudioPipelineFormatValue,
      zh.settingsAudioPipelineTargetLabel,
      zh.bridgeStatusLabel,
      zh.connectionBluetoothDeviceLabel,
      zh.connectionDriverLabel,
      zh.connectionSystemInputLabel,
      zh.menuSetDefaultInput,
      zh.connectionAutoRestoreGuardTitle,
      zh.connectionAutoRestoreGuardSubtitle('soundcore Work'),
      zh.settingsWifiJoinModeTitle,
      zh.settingsWifiJoinModeAuto,
      zh.settingsWifiJoinModeManual,
      zh.settingsWifiCapabilityNamed,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    // Default status: Bluetooth disconnected, driver/system input unchecked.
    expect(find.text(zh.menuStateDisconnected), findsOneWidget);
    expect(find.text(zh.connectionStatusNotChecked), findsNWidgets(2));
    expect(find.text('soundcore Work'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: audio pipeline, identity rows and guard switch use the '
      'generated copy', (tester) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    await _pump(tester, AppLocale.en);

    expect(find.text(zh.connectionAutoRestoreGuardTitle), findsNothing);
    for (final text in <String>[
      en.settingsSectionAudioPipeline,
      en.settingsAudioPipelineMicLabel,
      en.settingsAudioPipelineFormatLabel,
      en.settingsAudioPipelineFormatValue,
      en.settingsAudioPipelineTargetLabel,
      en.bridgeStatusLabel,
      en.connectionBluetoothDeviceLabel,
      en.connectionDriverLabel,
      en.connectionSystemInputLabel,
      en.menuSetDefaultInput,
      en.connectionAutoRestoreGuardTitle,
      en.connectionAutoRestoreGuardSubtitle('soundcore Work'),
      en.settingsWifiJoinModeTitle,
      en.settingsWifiJoinModeAuto,
      en.settingsWifiJoinModeManual,
      en.settingsWifiCapabilityNamed,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(find.text(en.menuStateDisconnected), findsOneWidget);
    expect(find.text(en.connectionStatusNotChecked), findsNWidgets(2));
    expect(find.text('soundcore Work'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: identity rows follow structured status without reading '
      'localized text', (tester) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = await _pump(tester, AppLocale.en);

    c.updateAudioInputStatus(audioInputStatus(isDefault: true));
    await tester.pump();
    expect(find.text(en.connectionDriverInstalled), findsOneWidget);
    expect(find.text(en.menuStateDisconnected), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-input-system')),
        matching: find.text('soundcore Work'),
      ),
      findsOneWidget,
    );

    c.updateAudioInputStatus(
      audioInputStatus(isDefault: false, defaultInputName: 'USB Mic'),
    );
    await tester.pump();
    expect(
      find.text(en.connectionSystemInputNamedDevice('USB Mic', 'soundcore Work')),
      findsOneWidget,
    );

    c.updateAudioInputStatus(
      audioInputStatus(isDefault: false, defaultInputName: null),
    );
    await tester.pump();
    expect(
      find.text(en.connectionSystemInputOtherDevice('soundcore Work')),
      findsOneWidget,
    );

    c.updateAudioInputStatus(audioInputStatus(isDefault: null));
    await tester.pump();
    expect(find.text(en.connectionSystemInputUnreadable), findsOneWidget);

    c.updateAudioInputStatus(audioInputStatus(pluginInstalled: false));
    await tester.pump();
    expect(find.text(en.connectionDriverNotInstalled), findsOneWidget);

    c.updateAudioInputStatus(audioInputStatus(deviceId: null));
    await tester.pump();
    expect(find.text(en.connectionDriverInstalledUnavailable), findsOneWidget);

    c.updateAudioInputStatus(audioInputStatus(supported: false));
    await tester.pump();
    expect(find.text(en.connectionStatusNotChecked), findsNWidgets(2));

    // Bluetooth link states come from the structured connection flags.
    c.connected = true;
    c.debugNotify();
    await tester.pump();
    expect(find.text(en.menuStateConnected), findsOneWidget);

    c.recording = true;
    c.debugNotify();
    await tester.pump();
    expect(find.text(en.connectionBluetoothConnectedRecording), findsOneWidget);

    c.connected = false;
    c.recording = false;
    c.bound = true;
    c.debugNotify();
    await tester.pump();
    expect(find.text(en.connectionBluetoothBoundNotConnected), findsOneWidget);

    c.bound = false;
    c.debugNotify();
    await tester.pump();
    expect(find.text(en.menuStateDisconnected), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: setting the default input shows the generated success '
      'toast', (tester) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = await _pump(tester, AppLocale.en);
    final button = find.byKey(const ValueKey('settings-fix-default-input'));
    await tester.ensureVisible(button);
    await tester.pump();

    c.fixDefaultInputResult = true;
    await tester.tap(button);
    await tester.pump();
    await _settle(
      tester,
      () => _snackTexts(
        tester,
      ).contains(en.connectionDefaultInputSetToast('soundcore Work')),
      reason: 'success toast',
    );
    expect(c.fixDefaultInputCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: failed default-input switch shows the generated manual '
      'path toast', (tester) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = await _pump(tester, AppLocale.en);
    final button = find.byKey(const ValueKey('settings-fix-default-input'));
    await tester.ensureVisible(button);
    await tester.pump();

    c.fixDefaultInputResult = false;
    await tester.tap(button);
    await tester.pump();
    await _settle(
      tester,
      () => _snackTexts(
        tester,
      ).contains(en.connectionDefaultInputSwitchFailedToast('soundcore Work')),
      reason: 'failure toast',
    );
    expect(c.fixDefaultInputCalls, 1);
    expect(tester.takeException(), isNull);
  });
}
