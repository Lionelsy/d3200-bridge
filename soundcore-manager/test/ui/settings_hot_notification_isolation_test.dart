// Settings page subscription isolation: a controller notification that does
// not change a setting the visible page depends on must not rebuild the page
// or its nested provider consumers. This pins the realtime-progress and
// live-partial hot paths (~150 ms notify cadence) off the settings UI.

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets(
    'unrelated controller notifications do not rebuild settings sections',
    (tester) async {
      final c = SettingsControlsController();
      addTearDown(c.dispose);
      await pumpLocalized(
        tester,
        const SettingsScreen(
          initialCategory: SettingsCategory.storageDiagnostics,
        ),
        locale: AppLocale.zh,
        size: const Size(720, 6000),
        controller: c,
      );
      await tester.pump();

      final rebuilt = <String>[];
      debugOnRebuildDirtyWidget = (element, _) {
        final name = element.widget.runtimeType.toString();
        if (name == 'SettingsScreen' ||
            name == '_AsrSection' ||
            name == '_StartupSection' ||
            name == '_BridgeStatusRow' ||
            name == '_AudioInputRows') {
          rebuilt.add(name);
        }
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);
      rebuilt.clear();

      // Generic controller notification (for example a live transcript draft
      // or the 150 ms realtime-progress tick).
      c.debugNotify();
      await tester.pump();
      expect(rebuilt, isEmpty);

      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          active: true,
          fileId: 1783917051,
          bytesReceived: 160,
          message: 'realtime progress',
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(rebuilt, isEmpty);

      // A preference the page actually renders still updates the page:
      // settingsReady gates the auto-WAV switch.
      Switch autoWav() => tester.widget<Switch>(
        find.descendant(
          of: find.byKey(const ValueKey('settings-auto-wav')),
          matching: find.byType(Switch),
        ),
      );
      expect(autoWav().onChanged, isNotNull);

      c.settingsReadyValue = false;
      c.debugNotify();
      await tester.pump();
      expect(autoWav().onChanged, isNull);
      expect(rebuilt, isNot(contains('_StartupSection')));
      expect(tester.takeException(), isNull);
    },
  );
}
