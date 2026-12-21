import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

/// Mounts [child] inside a localized [MaterialApp] for widget tests.
///
/// * Sets the test view to [size] at device pixel ratio 1 and applies
///   [textScale] (or [scale], its alias) through [MediaQuery].
/// * Resolves [locale] with [AppLocaleResolver] and wires
///   [AppL10n.supportedLocales] plus [AppL10n.delegates] into the app.
/// * Applies the same resolved locale to [AppL10n], and restores Chinese (the
///   documented default) and the view overrides in teardown.
/// * Wraps the app in a [ChangeNotifierProvider] when [controller] is given.
Future<void> pumpLocalized(
  WidgetTester tester,
  Widget child, {
  required AppLocale locale,
  Size size = const Size(800, 600),
  double textScale = 1.0,
  double? scale,
  ThemeData? theme,
  RecorderController? controller,
}) async {
  final effectiveScale = scale ?? textScale;
  final resolved = AppLocaleResolver.resolve(
    locale,
    AppLocaleResolver.systemLocales,
  );

  addTearDown(() {
    AppL10n.apply(const Locale('zh'));
  });

  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  AppL10n.apply(resolved);

  final app = MaterialApp(
    theme: theme,
    locale: resolved,
    supportedLocales: AppL10n.supportedLocales,
    localizationsDelegates: AppL10n.delegates,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(effectiveScale)),
      child: child!,
    ),
    home: child,
  );

  await tester.pumpWidget(
    controller == null
        ? app
        : ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: app,
          ),
  );

  // The tree's delegate resolves the locale synchronously; keep the global
  // lookup entry point in sync for widgets that read AppL10n.current.
  AppL10n.apply(resolved);
  await tester.pump();
}
