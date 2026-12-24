// Shared navigation helpers for the transcription Hub widget tests.
//
// `pumpAsrHub` mounts the settings page on the fake controller used by widget
// tests (no disk, Keychain or network) and waits until the ASR section has
// finished its local load. `openProfileEditor` navigates from the Hub to one
// profile's editor through the real edit button, so tests exercise the same
// interaction a user does.
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'localized_app.dart';
import 'settings_controls_fakes.dart';
import 'settings_surface_isolation.dart';

/// Pumps the settings page with the transcription Hub loaded.
Future<SettingsControlsController> pumpAsrHub(
  WidgetTester tester, {
  SettingsControlsController? controller,
  AppLocale locale = AppLocale.zh,
  Size size = const Size(720, 4000),
  double textScale = 1,
  bool disableAnimations = false,
}) async {
  installSettingsSurfaceIsolation();
  addTearDown(clearSettingsSurfaceIsolation);
  final c = controller ?? SettingsControlsController();
  addTearDown(c.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(
      key: UniqueKey(),
      initialCategory: SettingsCategory.speech,
    ),
    locale: locale,
    size: size,
    textScale: textScale,
    controller: c,
  );
  await settleAsrHub(tester);
  return c;
}

/// Waits until the local configuration load rendered the Hub.
Future<void> settleAsrHub(
  WidgetTester tester, {
  String reason = 'ASR Hub rendered',
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (find.byKey(const ValueKey('settings-asr-hub')).evaluate().isEmpty) {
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

/// Taps the edit action for [profileId] and verifies the editor fields are
/// visible.
Future<void> openProfileEditor(WidgetTester tester, String profileId) async {
  final edit = find.byKey(ValueKey('settings-asr-profile-edit-$profileId'));
  expect(edit, findsOneWidget, reason: 'profile $profileId edit action');
  await tester.ensureVisible(edit);
  await tester.pump();
  await tester.tap(edit);
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('settings-asr-label')),
    findsOneWidget,
    reason: 'profile editor opened for $profileId',
  );
}

/// Opens the Add service dialog and selects the vendor preset [presetId].
Future<void> addProfileFromPreset(WidgetTester tester, String presetId) async {
  final add = find.byKey(const ValueKey('settings-asr-add'));
  await tester.ensureVisible(add);
  await tester.pump();
  await tester.tap(add);
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('settings-asr-profile-dialog')),
    findsOneWidget,
    reason: 'add service dialog opened',
  );
  final vendor = find.byKey(const ValueKey('settings-asr-vendor'));
  await tester.ensureVisible(vendor);
  await tester.pump();
  await tester.tap(vendor);
  await tester.pumpAndSettle();
  final preset = find.byKey(ValueKey('settings-asr-preset-$presetId'));
  expect(preset, findsOneWidget, reason: 'preset $presetId in vendor menu');
  await tester.ensureVisible(preset);
  await tester.pump();
  await tester.tap(preset);
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('settings-asr-label')),
    findsOneWidget,
    reason: 'editor opened after picking $presetId',
  );
}
