import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));
  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));
  Finder iconButton(String tooltip) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == tooltip,
  );

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  void expectScrollableDialog(WidgetTester tester) {
    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    expect(tester.widget<AlertDialog>(dialog).scrollable, isTrue);
  }

  Future<void> tapDialogAction(WidgetTester tester, String label) async {
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text(label),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openLocalMenu(WidgetTester tester, String path) async {
    await tester.tap(row(path), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
  }

  testWidgets('local single and batch delete dialogs are scrollable', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _DialogController(localPath: path);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openLocalMenu(tester, path);
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-delete')));
    await tester.pumpAndSettle();
    expect(find.text('删除这个本地录音？'), findsOneWidget);
    expectScrollableDialog(tester);
    await tapDialogAction(tester, '取消');
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(row(path));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    expect(find.text('删除所选录音？'), findsOneWidget);
    expectScrollableDialog(tester);
    await tapDialogAction(tester, '取消');
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'device batch delete and BLE per-file download dialogs are scrollable',
    (tester) async {
      const fileId = 1700000000;
      final c = _DialogController(deviceFileId: fileId);
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('device-select-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(deviceRow(fileId));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('删除所选'));
      await tester.pumpAndSettle();
      expect(find.text('删除设备端录音？'), findsOneWidget);
      expectScrollableDialog(tester);
      await tapDialogAction(tester, '取消');
      expect(find.byType(AlertDialog), findsNothing);

      await tester.tap(find.byKey(const ValueKey('device-download-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('通过蓝牙逐个下载…'));
      await tester.pumpAndSettle();
      expect(find.text('通过蓝牙逐个下载'), findsOneWidget);
      expectScrollableDialog(tester);
      await tapDialogAction(tester, '取消');
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('device single delete dialog is scrollable', (tester) async {
    const fileId = 1700000000;
    final c = _DialogController(deviceFileId: fileId);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    final delete = find.descendant(
      of: deviceRow(fileId),
      matching: iconButton('在设备上删除'),
    );
    expect(delete, findsOneWidget);
    await tester.tap(delete);
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsOneWidget);
    expectScrollableDialog(tester);
    await tapDialogAction(tester, '取消');
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('single-row rename dialog is scrollable', (tester) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _DialogController(localPath: path);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openLocalMenu(tester, path);
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-rename')));
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsOneWidget);
    expectScrollableDialog(tester);
    expect(
      find.byKey(ValueKey('local-row-rename-input-$path')),
      findsOneWidget,
    );
    await tapDialogAction(tester, '取消');
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'error details dialog scrolls at 720x560 / 2x and keeps its keys and close action',
    (tester) async {
      final longError = List.filled(
        40,
        '连接失败：设备没有响应，请确认设备在附近并重试。',
      ).join();
      final c = _DialogController()..errorMessage = longError;
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        size: const Size(720, 560),
        scale: 2.0,
      );

      expect(find.byKey(const ValueKey('files-error-banner')), findsOneWidget);
      final detailsButton = find.text('详情');
      await tester.ensureVisible(detailsButton);
      await tester.pumpAndSettle();
      await tester.tap(detailsButton);
      await tester.pumpAndSettle();

      expect(find.text('错误详情'), findsOneWidget);
      expectScrollableDialog(tester);
      expect(
        find.byKey(const ValueKey('files-error-details-scroll')),
        findsOneWidget,
      );
      final details = tester.widget<SelectableText>(
        find.byKey(const ValueKey('files-error-details')),
      );
      expect(details.data, longError);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(SingleChildScrollView),
        ),
        findsWidgets,
      );

      final close = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('关闭'),
      );
      expect(close.hitTestable(), findsOneWidget);
      expect(tester.getRect(close).bottom, lessThan(560));
      await tester.drag(
        find.byKey(const ValueKey('files-error-details-scroll')),
        const Offset(0, -120),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tapDialogAction(tester, '关闭');
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets(
    'long hidden-selection delete confirmation stays scrollable and actionable at 720x560 / 2x',
    (tester) async {
      const alpha = '/tmp/1783917051_Alpha.wav';
      const beta = '/tmp/1783917052_Beta.wav';
      final c = _DialogController()
        ..exportedPaths = [beta, alpha]
        ..localPathsByFileId[1783917051] = alpha
        ..localPathsByFileId[1783917052] = beta;
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        size: const Size(720, 560),
        scale: 2.0,
      );

      await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('全选'));
      await tester.pumpAndSettle();
      expect(find.text('2 项'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('local-recording-search')),
        'Alpha',
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('local-hidden-selection')),
        findsOneWidget,
      );

      final deleteButton = find.byTooltip('删除所选');
      expect(deleteButton, findsOneWidget);
      await tester.tap(deleteButton);
      await tester.pumpAndSettle();
      expect(find.text('删除所选录音？'), findsOneWidget);
      expectScrollableDialog(tester);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('其中 1 项不在当前搜索结果中'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(SingleChildScrollView),
        ),
        findsWidgets,
      );
      for (final label in const ['取消', '删除']) {
        final action = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(label),
        );
        expect(action.hitTestable(), findsOneWidget);
        final rect = tester.getRect(action);
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(720));
        expect(rect.bottom, lessThanOrEqualTo(560));
      }
      final scroll = find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(SingleChildScrollView),
          )
          .first;
      await tester.drag(scroll, const Offset(0, -80));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tapDialogAction(tester, '取消');
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

class _DialogController extends RecorderController {
  _DialogController({String? localPath, int? deviceFileId})
    : super(loadPersistedState: false) {
    connected = true;
    if (localPath != null) exportedPaths = [localPath];
    if (deviceFileId != null) {
      files = [OfflineFileEntry(fileId: deviceFileId, sizeBytes: 160)];
    }
  }

  @override
  Future<bool> hasCompleteLocalExportCopy(int fileId) async => false;

  @override
  Future<void> refreshFilesOnTabEnter() async {}
}
