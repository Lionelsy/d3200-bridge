import 'package:anker_recorder/platform/library_search_focus.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<RecorderController> pumpHome(WidgetTester tester) async {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    tester.view.physicalSize = const Size(800, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: c,
        child: const MaterialApp(home: HomeScreen()),
      ),
    );
    await tester.pump();
    return c;
  }

  bool focused(WidgetTester tester, String key) {
    final editable = find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: find.byType(EditableText),
    );
    return tester.widget<EditableText>(editable).focusNode.hasFocus;
  }

  testWidgets('⌘F focuses the active local library search', (tester) async {
    await pumpHome(tester);
    expect(focused(tester, 'local-recording-search'), isFalse);

    LibrarySearchFocus.request();
    await tester.pump();
    await tester.pump();

    expect(focused(tester, 'local-recording-search'), isTrue);
  });

  testWidgets('⌘F follows the visible library tab', (tester) async {
    await pumpHome(tester);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();

    LibrarySearchFocus.request();
    await tester.pump();
    await tester.pump();

    expect(focused(tester, 'device-recording-search'), isTrue);
  });
}
