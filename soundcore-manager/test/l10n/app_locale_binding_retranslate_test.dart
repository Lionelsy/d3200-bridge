// `AppLocaleBinding` orchestration: an effective locale change must call
// `controller.retranslate()` before scheduling the post-frame login-item
// status refresh, report each effective locale once, and stay quiet for
// duplicate notifications.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_locale_binding.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_controls_fakes.dart';

class _TrackingBindingController extends RecorderController {
  _TrackingBindingController({
    this.ready = true,
    this.locale = AppLocale.system,
  }) : super(
         loadPersistedState: false,
         loginItemService: SilentLoginItemService(),
         audioInputService: RecordingAudioInputService(),
       );

  bool ready;
  AppLocale locale;
  int retranslateCalls = 0;
  int refreshCalls = 0;
  final List<bool> refreshSilent = <bool>[];
  final List<String> order = <String>[];

  @override
  AppLocale get appLocale => locale;

  @override
  bool get settingsReady => ready;

  @override
  void retranslate() {
    retranslateCalls++;
    order.add('retranslate');
    super.retranslate();
  }

  @override
  Future<void> refreshLoginItemStatus({bool silent = false}) async {
    refreshCalls++;
    refreshSilent.add(silent);
    order.add('refresh');
    // No status is known yet in this test, so the controller treats a silent
    // and a visible read identically; recording the argument is the contract.
    await super.refreshLoginItemStatus();
  }

  void changeAppLocale(AppLocale value) {
    locale = value;
    notifyListeners();
  }

  void completeSettingsLoad(AppLocale persisted) {
    locale = persisted;
    ready = true;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  testWidgets(
    'locale changes run retranslate then the post-frame login-item refresh',
    (tester) async {
      final controller = _TrackingBindingController();
      addTearDown(controller.dispose);
      final applied = <Locale>[];

      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: AppLocaleBinding(
            onLocaleApplied: applied.add,
            builder: (context, locale) => MaterialApp(
              locale: locale,
              supportedLocales: AppL10n.supportedLocales,
              localizationsDelegates: AppL10n.delegates,
              home: Builder(
                builder: (context) => Text(context.l10n.settingsLanguageSystem),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(applied, const <Locale>[Locale('zh')]);
      expect(
        controller.retranslateCalls,
        1,
        reason: 'the first report retranslates even when bootstrap already applied zh',
      );
      expect(controller.refreshCalls, 0);

      controller.changeAppLocale(AppLocale.en);
      await _pumpUntil(
        tester,
        () =>
            AppL10n.locale == const Locale('en') &&
            controller.refreshCalls == 1 &&
            find.text('Follow system').evaluate().isNotEmpty,
      );
      await tester.pump();

      expect(applied, const <Locale>[Locale('zh'), Locale('en')]);
      expect(controller.retranslateCalls, 2);
      expect(controller.refreshCalls, 1);
      expect(controller.order, const <String>[
        'retranslate',
        'retranslate',
        'refresh',
      ], reason: 'retranslate must run before the post-frame refresh');
      expect(controller.refreshSilent, const <bool>[
        true,
      ], reason: 'the post-frame login-item refresh is silent');

      // Re-notifying the same preference does not re-apply or refresh.
      controller.changeAppLocale(AppLocale.en);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.retranslateCalls, 2);
      expect(controller.refreshCalls, 1);
      expect(applied, const <Locale>[Locale('zh'), Locale('en')]);

      controller.changeAppLocale(AppLocale.zh);
      await _pumpUntil(
        tester,
        () =>
            AppL10n.locale == const Locale('zh') &&
            controller.retranslateCalls == 3 &&
            controller.refreshCalls == 2,
      );
      await tester.pump();
      expect(applied, const <Locale>[Locale('zh'), Locale('en'), Locale('zh')]);
      expect(controller.order, const <String>[
        'retranslate',
        'retranslate',
        'refresh',
        'retranslate',
        'refresh',
      ]);
      expect(controller.refreshSilent, const <bool>[
        true,
        true,
      ], reason: 'every locale-change login-item refresh is silent');
      expect(find.text('跟随系统'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the first report retranslates even when bootstrap already applied the locale',
    (tester) async {
      AppL10n.apply(const Locale('en'));
      addTearDown(() => AppL10n.apply(const Locale('zh')));
      final controller = _TrackingBindingController(
        ready: false,
        locale: AppLocale.en,
      );
      addTearDown(controller.dispose);
      final applied = <Locale>[];

      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: AppLocaleBinding(
            onLocaleApplied: applied.add,
            builder: (context, locale) => MaterialApp(
              locale: locale,
              supportedLocales: AppL10n.supportedLocales,
              localizationsDelegates: AppL10n.delegates,
              home: Builder(
                builder: (context) => Text(context.l10n.settingsLanguageSystem),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(controller.retranslateCalls, 0);
      expect(controller.refreshCalls, 0);
      expect(applied, isEmpty);

      controller.completeSettingsLoad(AppLocale.en);
      await _pumpUntil(
        tester,
        () => controller.retranslateCalls == 1 && applied.isNotEmpty,
      );
      await tester.pump();

      expect(applied, const <Locale>[Locale('en')]);
      expect(controller.retranslateCalls, 1);
      expect(controller.refreshCalls, 0);
      expect(controller.order, const <String>['retranslate']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a persisted explicit locale applied after settings load triggers both '
    'retranslate and refresh',
    (tester) async {
      final controller = _TrackingBindingController(
        ready: false,
        locale: AppLocale.zh,
      );
      addTearDown(controller.dispose);
      final applied = <Locale>[];

      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: AppLocaleBinding(
            onLocaleApplied: applied.add,
            builder: (context, locale) => MaterialApp(
              locale: locale,
              supportedLocales: AppL10n.supportedLocales,
              localizationsDelegates: AppL10n.delegates,
              home: Builder(
                builder: (context) => Text(context.l10n.settingsLanguageSystem),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(AppL10n.locale, const Locale('zh'));
      expect(controller.retranslateCalls, 0);
      expect(controller.refreshCalls, 0);
      expect(applied, isEmpty);

      controller.completeSettingsLoad(AppLocale.en);
      await _pumpUntil(
        tester,
        () =>
            AppL10n.locale == const Locale('en') &&
            controller.refreshCalls == 1,
      );
      await tester.pump();

      expect(applied, const <Locale>[Locale('en')]);
      expect(controller.retranslateCalls, 1);
      expect(controller.refreshCalls, 1);
      expect(controller.order, const <String>['retranslate', 'refresh']);
      expect(find.text('Follow system'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration step = const Duration(milliseconds: 20),
  Duration limit = const Duration(seconds: 5),
}) async {
  var elapsed = Duration.zero;
  while (!condition() && elapsed < limit) {
    await tester.pump(step);
    elapsed += step;
  }
  if (!condition()) {
    fail('timed out waiting for the binding condition');
  }
}
