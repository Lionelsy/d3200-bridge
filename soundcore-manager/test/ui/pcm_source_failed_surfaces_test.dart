// User-visible surfaces for the listener bind failure: Settings shows the
// failed label, reason, next step and unconfirmed axes in zh and en, Home
// shows the bridge notice and keeps the default-input notice hidden, and the
// menu bar reports the failure through its error row within the rune budget.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/settings_surface_isolation.dart';

/// Connected controller with a quiet library for the Home surface.
class _HomeSurfaceController extends RecorderController {
  _HomeSurfaceController() : super(loadPersistedState: false) {
    connected = true;
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  bool get shouldShowAutoDeleteNotice => false;
}

const AudioInputStatus _foreignDefaultInput = AudioInputStatus(
  supported: true,
  pluginInstalled: true,
  deviceId: 42,
  isDefault: false,
  defaultInputName: 'USB Microphone',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSettingsSurfaceIsolation();
    AppL10n.apply(const Locale('zh'));
  });
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets(
    'Settings shows the listener failure label, reason, next step and unconfirmed axes in zh',
    (tester) async {
      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);
      controller.updateBridgeHealth(const BridgeHealth.tcpBindFailed());

      await pumpLocalized(
        tester,
        const SettingsScreen(initialCategory: SettingsCategory.audioDevice),
        locale: AppLocale.zh,
        size: const Size(720, 1600),
        theme: AppTheme.light,
        controller: controller,
      );

      final zh = lookupAppLocalizations(const Locale('zh'));
      final status = find.byKey(const ValueKey('settings-bridge-status'));
      expect(status, findsOneWidget);
      expect(
        find.descendant(of: status, matching: find.text(zh.healthLabelFailed)),
        findsOneWidget,
        reason: 'a bind failure uses the failed label',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('settings-bridge-reason')))
            .data,
        zh.healthReasonTcpBindFailed,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('settings-bridge-next-step')),
            )
            .data,
        zh.healthNextStepTcpBindFailed,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('settings-bridge-axes')))
            .data,
        zh.healthAxisSummary(
          zh.healthAxisUnknown,
          zh.healthAxisUnknown,
          zh.healthAxisUnknown,
        ),
      );
      expect(controller.bridgeHealth.endToEndReady, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Settings shows the listener failure label, reason, next step and unconfirmed axes in en',
    (tester) async {
      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);
      controller.updateBridgeHealth(const BridgeHealth.tcpBindFailed());

      await pumpLocalized(
        tester,
        const SettingsScreen(initialCategory: SettingsCategory.audioDevice),
        locale: AppLocale.en,
        size: const Size(720, 1600),
        theme: AppTheme.light,
        controller: controller,
      );

      final en = lookupAppLocalizations(const Locale('en'));
      final status = find.byKey(const ValueKey('settings-bridge-status'));
      expect(status, findsOneWidget);
      expect(
        find.descendant(of: status, matching: find.text(en.healthLabelFailed)),
        findsOneWidget,
        reason: 'a bind failure uses the failed label',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('settings-bridge-reason')))
            .data,
        en.healthReasonTcpBindFailed,
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('settings-bridge-next-step')),
            )
            .data,
        en.healthNextStepTcpBindFailed,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('settings-bridge-axes')))
            .data,
        en.healthAxisSummary(
          en.healthAxisUnknown,
          en.healthAxisUnknown,
          en.healthAxisUnknown,
        ),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Home shows the listener failure notice and hides the default-input notice',
    (tester) async {
      final controller = _HomeSurfaceController();
      addTearDown(controller.dispose);
      controller.updateBridgeHealth(const BridgeHealth.tcpBindFailed());
      controller.updateAudioInputStatus(_foreignDefaultInput);
      expect(controller.audioInput.needsAttention, isTrue);

      await pumpLocalized(
        tester,
        const HomeScreen(),
        locale: AppLocale.zh,
        size: const Size(800, 700),
        theme: AppTheme.light,
        controller: controller,
      );

      final zh = lookupAppLocalizations(const Locale('zh'));
      final notice = find.byKey(const ValueKey('workbench-bridge-notice'));
      expect(notice, findsOneWidget);
      final banner = tester.widget<InlineBanner>(notice);
      expect(banner.title, zh.healthReasonTcpBindFailed);
      expect(banner.message, zh.healthNextStepTcpBindFailed);
      expect(
        find.descendant(
          of: notice,
          matching: find.text(zh.healthReasonTcpBindFailed),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: notice,
          matching: find.text(zh.healthNextStepTcpBindFailed),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('workbench-default-input-notice')),
        findsNothing,
        reason: 'the bridge cause stays the only Home banner',
      );
      expect(tester.takeException(), isNull);
    },
  );

  test('the menu bar error shows the listener failure reason and next step in zh within the rune budget', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    controller.connected = true;
    controller.updateBridgeHealth(const BridgeHealth.tcpBindFailed());

    final snapshot = MenuBarSnapshot.fromController(controller);
    final expected = zh.snapshotBridgeErrorWithStep(
      zh.healthReasonTcpBindFailed,
      zh.healthNextStepTcpBindFailed,
    );
    expect(snapshot.error, expected);
    expect(snapshot.error, contains(zh.healthReasonTcpBindFailed));
    expect(snapshot.error, contains(zh.healthNextStepTcpBindFailed));
    expect(
      snapshot.error!.runes.length,
      lessThanOrEqualTo(44),
      reason: 'the composed zh error must fit the two-line menu-bar budget',
    );
    expect(snapshot.toJson().keys, hasLength(25));
    expect(snapshot.toJson()['error'], snapshot.error);
  });

  test('the menu bar error composes the English listener failure copy from the ARB', () {
    final en = lookupAppLocalizations(const Locale('en'));
    final previous = AppL10n.locale;
    addTearDown(() => AppL10n.apply(previous));
    AppL10n.apply(const Locale('en'));
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    controller.connected = true;
    controller.updateBridgeHealth(const BridgeHealth.tcpBindFailed());

    final snapshot = MenuBarSnapshot.fromController(controller);
    expect(
      snapshot.error,
      en.snapshotBridgeErrorWithStep(
        en.healthReasonTcpBindFailed,
        en.healthNextStepTcpBindFailed,
      ),
    );
    expect(snapshot.error, contains(en.healthReasonTcpBindFailed));
    expect(snapshot.error, contains(en.healthNextStepTcpBindFailed));
    expect(snapshot.error, isNot(contains('..')));
    expect(snapshot.toJson().keys, hasLength(25));
    expect(snapshot.toJson()['error'], snapshot.error);
  });

  test('a failed listener bind still shows the menu bar error while the device is disconnected', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    expect(controller.connected, isFalse);
    controller.updateBridgeHealth(const BridgeHealth.tcpBindFailed());

    final snapshot = MenuBarSnapshot.fromController(controller);
    expect(
      snapshot.error,
      zh.snapshotBridgeErrorWithStep(
        zh.healthReasonTcpBindFailed,
        zh.healthNextStepTcpBindFailed,
      ),
    );
    expect(snapshot.toJson().keys, hasLength(25));
  });
}
