// Clamped workbench splits keep the preferred width when a keyboard or
// semantic step does not change the rendered width.

import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/home/workbench_split.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _listKey = ValueKey('confirm-list-pane');
const _detailKey = ValueKey('confirm-detail-pane');
const _handleKey = ValueKey('workbench-pane-handle');

class _Harness extends StatelessWidget {
  const _Harness({
    required this.width,
    required this.rowWidth,
    required this.committed,
  });

  final ValueNotifier<double> width;
  final ValueNotifier<double> rowWidth;
  final List<double> committed;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: ValueListenableBuilder<double>(
            valueListenable: rowWidth,
            builder: (context, available, _) => SizedBox(
              width: available,
              height: 400,
              child: WorkbenchSplit(
                width: width,
                onWidthCommitted: committed.add,
                listPane: Container(
                  key: _listKey,
                  color: const Color(0xFF101010),
                ),
                detailPane: Container(
                  key: _detailKey,
                  color: const Color(0xFF202020),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

double _listWidth(WidgetTester tester) =>
    tester.getSize(find.byKey(_listKey)).width;

void _useLargeSurface(WidgetTester tester) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(1400, 900);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  testWidgets(
    'an invisible arrow-right step on a clamped pane keeps the saved preference',
    (tester) async {
      _useLargeSurface(tester);
      // 920 - 8 handle - 480 detail floor = 432 max allowed.
      final width = ValueNotifier<double>(440);
      final rowWidth = ValueNotifier<double>(920);
      addTearDown(width.dispose);
      addTearDown(rowWidth.dispose);
      final committed = <double>[];

      await tester.pumpWidget(
        _Harness(width: width, rowWidth: rowWidth, committed: committed),
      );
      expect(_listWidth(tester), closeTo(432, 0.5));

      await tester.tap(find.byKey(_handleKey));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();

      expect(committed, isEmpty);
      expect(_listWidth(tester), closeTo(432, 0.5));
      expect(
        width.value,
        440,
        reason: 'a clamped no-op keyboard step must not overwrite the preference',
      );

      rowWidth.value = 1180;
      await tester.pump();
      expect(
        _listWidth(tester),
        closeTo(440, 0.5),
        reason: 'widening the row must restore the saved preference',
      );
    },
  );

  testWidgets(
    'a drag that returns to its clamped start keeps the saved preference',
    (tester) async {
      _useLargeSurface(tester);
      final width = ValueNotifier<double>(440);
      final rowWidth = ValueNotifier<double>(920);
      addTearDown(width.dispose);
      addTearDown(rowWidth.dispose);
      final committed = <double>[];

      await tester.pumpWidget(
        _Harness(width: width, rowWidth: rowWidth, committed: committed),
      );
      expect(_listWidth(tester), closeTo(432, 0.5));

      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(_handleKey)),
      );
      await gesture.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(402, 0.5));

      await gesture.moveBy(const Offset(30, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(432, 0.5));
      await gesture.up();
      await tester.pump();

      expect(committed, isEmpty);
      expect(
        width.value,
        440,
        reason: 'dragging back to the clamped start must not rewrite the preference',
      );

      rowWidth.value = 1180;
      await tester.pump();
      expect(
        _listWidth(tester),
        closeTo(440, 0.5),
        reason: 'widening the row must restore the saved preference',
      );
    },
  );

  testWidgets(
    'semantics increase on a clamped pane keeps the saved preference',
    (tester) async {
      _useLargeSurface(tester);
      final semantics = tester.ensureSemantics();
      final width = ValueNotifier<double>(440);
      final rowWidth = ValueNotifier<double>(920);
      addTearDown(width.dispose);
      addTearDown(rowWidth.dispose);
      final committed = <double>[];

      try {
        await tester.pumpWidget(
          _Harness(width: width, rowWidth: rowWidth, committed: committed),
        );
        final slider = tester.widget<Semantics>(
          find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.slider == true,
          ),
        );
        slider.properties.onIncrease!();
        await tester.pump();

        expect(committed, isEmpty);
        expect(
          width.value,
          440,
          reason: 'a clamped semantic increase must not overwrite the preference',
        );
        expect(
          AppLayout.listPaneMaxWidth,
          greaterThanOrEqualTo(440),
          reason: 'the preference above the clamp must be representable',
        );
      } finally {
        semantics.dispose();
      }
    },
  );
}
