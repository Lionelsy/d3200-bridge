// Shared widget copy: InlineBanner defaults and BatteryRing/BatteryGauge
// labels follow the active locale instead of hard-coded Chinese.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  testWidgets('InlineBanner default actions follow the locale', (tester) async {
    var detailsCalls = 0;
    var dismissCalls = 0;
    await pumpLocalized(
      tester,
      Scaffold(
        body: InlineBanner(
          title: 'Title',
          message: 'Message',
          onDetails: () => detailsCalls++,
          onDismiss: () => dismissCalls++,
        ),
      ),
      locale: AppLocale.zh,
      size: const Size(600, 400),
    );
    expect(find.text(zh.commonDetails), findsOneWidget);
    expect(find.byTooltip(zh.commonClose), findsOneWidget);
    expect(find.text(en.commonDetails), findsNothing);
    await tester.tap(find.text(zh.commonDetails));
    await tester.tap(find.byTooltip(zh.commonClose));
    expect(detailsCalls, 1);
    expect(dismissCalls, 1);

    await pumpLocalized(
      tester,
      Scaffold(
        body: InlineBanner(
          title: 'Title',
          message: 'Message',
          onDetails: () {},
          onDismiss: () {},
        ),
      ),
      locale: AppLocale.en,
      size: const Size(600, 400),
    );
    expect(find.text(en.commonDetails), findsOneWidget);
    expect(find.text(en.commonDetails), isNot(zh.commonDetails));
    expect(find.byTooltip(en.commonClose), findsOneWidget);
    expect(find.text(zh.commonDetails), findsNothing);
    expect(find.byTooltip(zh.commonClose), findsNothing);

    await pumpLocalized(
      tester,
      Scaffold(
        body: InlineBanner(
          title: 'Title',
          message: 'Message',
          detailsLabel: 'Custom action',
          onDetails: () {},
        ),
      ),
      locale: AppLocale.en,
      size: const Size(600, 400),
    );
    expect(find.text('Custom action'), findsOneWidget);
    expect(find.text(en.commonDetails), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('BatteryRing common labels follow the locale', (tester) async {
    await pumpLocalized(
      tester,
      const Scaffold(
        body: Column(
          children: [
            BatteryRing(percent: null),
            BatteryRing(percent: 50),
            BatteryRing(percent: 50, charging: true),
          ],
        ),
      ),
      locale: AppLocale.en,
      size: const Size(400, 500),
    );
    expect(find.text(en.commonBattery), findsNWidgets(2));
    expect(find.text(en.commonCharging), findsOneWidget);
    expect(find.text(zh.commonBattery), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == en.commonBatteryUnknown,
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Semantics &&
            w.properties.label == en.commonBatteryChargingLabel('50%'),
      ),
      findsOneWidget,
    );

    await pumpLocalized(
      tester,
      const Scaffold(
        body: Column(
          children: [
            BatteryRing(percent: null),
            BatteryRing(percent: 50),
            BatteryRing(percent: 50, charging: true),
          ],
        ),
      ),
      locale: AppLocale.zh,
      size: const Size(400, 500),
    );
    expect(find.text(zh.commonBattery), findsNWidgets(2));
    expect(find.text(zh.commonCharging), findsOneWidget);
    expect(find.text(en.commonBattery), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == zh.commonBatteryUnknown,
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Semantics &&
            w.properties.label == zh.commonBatteryChargingLabel('50%'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('BatteryGauge semantics label follows the locale', (tester) async {
    await pumpLocalized(
      tester,
      const Scaffold(
        body: Column(
          children: [
            BatteryGauge(percent: null),
            BatteryGauge(percent: 50, charging: true),
          ],
        ),
      ),
      locale: AppLocale.en,
      size: const Size(400, 300),
    );
    final gauges = tester
        .widgetList<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator),
        )
        .toList();
    expect(gauges, hasLength(2));
    expect(gauges.every((g) => g.semanticsLabel == en.commonBattery), isTrue);
    expect(gauges.every((g) => g.semanticsLabel != zh.commonBattery), isTrue);
    expect(find.text('—'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);

    await pumpLocalized(
      tester,
      const Scaffold(
        body: Column(
          children: [
            BatteryGauge(percent: null),
            BatteryGauge(percent: 50, charging: true),
          ],
        ),
      ),
      locale: AppLocale.zh,
      size: const Size(400, 300),
    );
    final zhGauges = tester
        .widgetList<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator),
        )
        .toList();
    expect(zhGauges.every((g) => g.semanticsLabel == zh.commonBattery), isTrue);
    expect(find.text('50%'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
