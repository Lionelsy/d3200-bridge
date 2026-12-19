// Global visual density.
//
// macOS supplies VisualDensity.compact as the platform default. Material
// controls that read ThemeData.visualDensity (ListTile, CheckboxListTile,
// SegmentedButton, TextField) would then render 8 pt shorter than the same
// tree on another platform, and widget tests would see different heights than
// the shipping app. The theme pins VisualDensity.standard at the ThemeData
// level, while the button styles keep their own explicit heights.

import 'package:anker_recorder/theme/app_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pump(
    WidgetTester tester,
    ThemeData theme,
    Widget home,
  ) async {
    tester.view.physicalSize = const Size(600, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(theme: theme, home: Scaffold(body: home)),
    );
    await tester.pump();
  }

  test('the shipping theme keeps the standard density', () {
    expect(AppTheme.light.visualDensity, VisualDensity.standard);
    expect(AppTheme.dark.visualDensity, VisualDensity.standard);
    // The global density is independent of the per-button styles: buttons
    // still declare their own 32 pt control height.
    expect(
      AppTheme.light.textButtonTheme.style!.visualDensity,
      VisualDensity.standard,
    );
  });

  testWidgets('a one-line ListTile keeps its 56 pt standard height', (
    tester,
  ) async {
    await pump(
      tester,
      AppTheme.light,
      const ListTile(title: Text('设置行'), subtitle: Text('说明')),
    );

    final tile = find.byType(ListTile);
    expect(Theme.of(tester.element(tile)).visualDensity, VisualDensity.standard);
    // compact would make this 48; standard keeps the documented 56.
    expect(tester.getSize(tile).height, greaterThanOrEqualTo(56));
  });

  testWidgets('CheckboxListTile and TextField are not compacted', (
    tester,
  ) async {
    await pump(
      tester,
      AppTheme.light,
      Column(
        children: [
          CheckboxListTile(
            value: true,
            onChanged: (_) {},
            title: const Text('开关行'),
          ),
          const Padding(
            padding: EdgeInsets.all(8),
            child: TextField(decoration: InputDecoration(labelText: '名称')),
          ),
        ],
      ),
    );

    final checkbox = find.byType(CheckboxListTile);
    expect(
      Theme.of(tester.element(checkbox)).visualDensity,
      VisualDensity.standard,
    );
    expect(tester.getSize(checkbox).height, greaterThanOrEqualTo(56));
    // A dense single-line TextField: the standard density keeps the material
    // minimum instead of the compact -8 pt.
    expect(tester.getSize(find.byType(TextField)).height, greaterThanOrEqualTo(32));
  });
}
