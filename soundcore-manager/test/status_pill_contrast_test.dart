// A2: the live take pill's red text must be readable on its actual background
// while the pill keeps the record colour identity.
//
// `AppColors.record` on a 14% record tint over the page is only ~3.86:1 at
// 12 pt; the live pill therefore paints an opaque `recordFill` and borrows
// `AppColors.danger` for the text (~5.31:1). The dot/border keep `record`, and
// every other StatusPill call site keeps the shared tint (A2 makes no global
// AA claim).

import 'dart:io';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/home/workbench_header.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

/// WCAG 2.1 contrast ratio (ignores alpha, as `computeLuminance` does).
double contrast(Color foreground, Color background) {
  final a = foreground.computeLuminance();
  final b = background.computeLuminance();
  final lighter = a > b ? a : b;
  final darker = a > b ? b : a;
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('danger text on the opaque record fill clears WCAG AA', () {
    final ratio = contrast(AppColors.danger, AppColors.recordFill);
    expect(
      ratio,
      greaterThanOrEqualTo(4.5),
      reason: 'record 文字在当前合成底上不足，必须用实测 ${ratio.toStringAsFixed(4)}:1',
    );
  });

  testWidgets('a default StatusPill keeps the shared 14% tint', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: Center(
            child: StatusPill(label: '已连接', color: AppColors.success),
          ),
        ),
      ),
    );

    final pill = find.byType(StatusPill);
    final container = tester.widget<Container>(
      find.descendant(of: pill, matching: find.byType(Container)).first,
    );
    final decoration = container.decoration! as BoxDecoration;
    expect(decoration.color, AppColors.success.withValues(alpha: 0.14));
    expect(
      tester.widget<Text>(find.text('已连接')).style!.color,
      AppColors.success,
    );
  });

  // The other four call sites (device screen status pill x2, scan sheet
  // signal pill x2) deliberately keep the shared tint; a new one that opts
  // into fillColor/textColor must be reviewed for contrast instead of silently
  // joining the live-pill exception.
  test('only the live take pill overrides the shared tint', () {
    for (final path in const [
      'lib/ui/screens/device_screen.dart',
      'lib/ui/widgets/scan_sheet.dart',
    ]) {
      final source = File(path).readAsStringSync();
      expect(
        'StatusPill('.allMatches(source).length,
        2,
        reason: '$path 的 StatusPill 调用点数量变了，请核对 A2 的对比度契约',
      );
      expect(source.contains('fillColor:'), isFalse, reason: '$path 不应覆盖底');
      expect(source.contains('textColor:'), isFalse, reason: '$path 不应覆盖字色');
    }

    final header = File('lib/ui/home/workbench_header.dart').readAsStringSync();
    expect(header, contains('fillColor: pillFillColor'));
    expect(header, contains('textColor: pillTextColor'));
  });

  testWidgets('the live pill paints recordFill, danger text and a record dot', (
    tester,
  ) async {
    final c = _LiveTakeController();
    addTearDown(c.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: const MaterialApp(
          home: Scaffold(
            body: WorkbenchHeader(subtitle: null, horizontalPadding: 16),
          ),
        ),
      ),
    );
    await tester.pump();

    final pillFinder = find.byKey(const ValueKey('workbench-take-pill'));
    expect(pillFinder, findsOneWidget);
    final pill = tester.widget<StatusPill>(pillFinder);
    expect(pill.color, AppColors.record);
    expect(pill.fillColor, AppColors.recordFill);
    expect(pill.textColor, AppColors.danger);

    final container = tester.widget<Container>(
      find.descendant(of: pillFinder, matching: find.byType(Container)).first,
    );
    final decoration = container.decoration! as BoxDecoration;
    expect(decoration.color, AppColors.recordFill);
    expect(decoration.color!.a, 1.0, reason: 'live pill 的底必须不透明');
    expect(
      (decoration.border! as Border).top.color,
      AppColors.record.withValues(alpha: 0.35),
    );

    final label = tester.widget<Text>(
      find.descendant(of: pillFinder, matching: find.text('录音中')),
    );
    expect(label.style!.color, AppColors.danger);

    // The record identity stays on the dot/icon, not on the text.
    final icon = tester.widget<Icon>(
      find.descendant(
        of: pillFinder,
        matching: find.byIcon(Icons.fiber_manual_record_rounded),
      ),
    );
    expect(icon.color, AppColors.record);

    expect(
      contrast(label.style!.color!, decoration.color!),
      greaterThanOrEqualTo(4.5),
    );
  });
}

/// A live take without any BLE link; the header only needs the take state.
class _LiveTakeController extends RecorderController {
  _LiveTakeController() : super(loadPersistedState: false);

  final RecordingReference reference = const RecordingReference(
    sessionId: 'a2-live-take',
  );

  @override
  RecordingReference? get currentRecordingReference => reference;

  @override
  RecordingViewData recordingView(RecordingReference ref) => RecordingViewData(
    reference: ref,
    title: '当前录音',
    text: '',
    live: true,
    audioLocked: true,
  );
}
