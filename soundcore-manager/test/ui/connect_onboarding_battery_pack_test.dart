// Onboarding battery card fallback icons follow the structured product pack,
// not the localized label text.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';

/// Fails every asset load so each product image renders its fallback icon.
class _MissingAssetBundle extends AssetBundle {
  @override
  Future<ByteData> load(String key) async {
    throw StateError('missing asset: $key');
  }
}

class _BatteryPackController extends RecorderController {
  _BatteryPackController() : super(loadPersistedState: false) {
    connected = true;
    activeDevice = ScannedDevice(
      id: 'A',
      name: 'soundcore Work',
      rssi: -40,
      isD3200: true,
    );
  }

  DeviceInfoModel? deviceInfo;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) => deviceInfo;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  Future<void> pumpOnboarding(
    WidgetTester tester,
    _BatteryPackController controller, {
    required AppLocale locale,
  }) async {
    await pumpLocalized(
      tester,
      DefaultAssetBundle(
        bundle: _MissingAssetBundle(),
        child: Scaffold(
          body: Center(
            child: SizedBox(
              width: 390,
              height: 760,
              child: ConnectOnboarding(onDone: () {}, onClose: () {}),
            ),
          ),
        ),
      ),
      locale: locale,
      size: const Size(390, 844),
      theme: AppTheme.light,
      controller: controller,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('battery card fallback icons follow the pack in Chinese', (
    tester,
  ) async {
    final c = _BatteryPackController()
      ..deviceInfo = DeviceInfoModel(battery: 30, boxBattery: 0);
    addTearDown(c.dispose);
    await pumpOnboarding(tester, c, locale: AppLocale.zh);

    expect(find.text(zh.deviceMicLabel), findsOneWidget);
    expect(find.text(zh.deviceBoxLabel), findsOneWidget);
    final micIcon = find.byIcon(Icons.mic_external_on_rounded);
    final boxIcon = find.byIcon(Icons.battery_charging_full_rounded);
    expect(micIcon, findsOneWidget);
    expect(boxIcon, findsOneWidget);
    expect(tester.getCenter(micIcon).dx, lessThan(tester.getCenter(boxIcon).dx));
    expect(tester.takeException(), isNull);
  });

  testWidgets('battery card fallback icons follow the pack in English', (
    tester,
  ) async {
    final c = _BatteryPackController()
      ..deviceInfo = DeviceInfoModel(battery: 30, boxBattery: 0);
    addTearDown(c.dispose);
    await pumpOnboarding(tester, c, locale: AppLocale.en);

    expect(find.text(en.deviceMicLabel), findsOneWidget);
    expect(find.text(en.deviceBoxLabel), findsOneWidget);
    expect(find.textContaining('盒'), findsNothing);
    final micIcon = find.byIcon(Icons.mic_external_on_rounded);
    final boxIcon = find.byIcon(Icons.battery_charging_full_rounded);
    expect(micIcon, findsOneWidget);
    expect(boxIcon, findsOneWidget);
    expect(tester.getCenter(micIcon).dx, lessThan(tester.getCenter(boxIcon).dx));
    expect(tester.takeException(), isNull);
  });
}
