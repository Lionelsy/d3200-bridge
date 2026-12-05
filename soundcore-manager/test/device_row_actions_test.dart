// A2: device-row download/delete must be discoverable without hover, reachable
// from the keyboard, and announced exactly once.
//
// The row used to keep both 48 pt IconButtons inside an `AnimatedOpacity(0)`:
// laid out, focusable and clickable, but invisible and absent from the
// semantics tree (`RenderOpacity` skips its subtree while alpha is 0). These
// tests pin the always-visible replacement: no opacity layer, tooltip
// semantics on the action nodes, one row label that already says「已下载」, and
// a keyboard-only download path.
//
// Semantics-label finders only compare `SemanticsNode.label`; a Tooltip only
// publishes `SemanticsData.tooltip` (and IconButton adds button/enabled), so
// every action assertion goes through `find.byTooltip` +
// `getSemantics(...).getSemanticsData()` after `ensureSemantics()`.

import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart' show SemanticsData, SemanticsNode;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder iconButton(String tooltip) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == tooltip,
  );
  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));
  Finder rowSemantics(int id) =>
      find.byKey(ValueKey('device-row-semantics-$id'));

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: const MaterialApp(home: Scaffold(body: FilesBody())),
      ),
    );
    await tester.pump();
  }

  Future<void> openDeviceTab(WidgetTester tester, int count) async {
    await tester.tap(find.text('设备端 ($count)'));
    await tester.pumpAndSettle();
  }

  /// Every descendant semantics node under [root], pre-order.
  List<SemanticsData> descendantSemantics(SemanticsNode root) {
    final out = <SemanticsData>[];
    void visit(SemanticsNode node) {
      node.visitChildren((child) {
        out.add(child.getSemanticsData());
        visit(child);
        return true;
      });
    }

    visit(root);
    return out;
  }

  List<SemanticsData> actionNodes(SemanticsNode row) => descendantSemantics(
    row,
  ).where((data) => data.flagsCollection.isButton).toList();

  /// Whether keyboard focus currently sits on [finder] or inside it.
  bool focusWithin(Finder finder) {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return false;
    if (finder.evaluate().contains(context)) return true;
    var found = false;
    context.visitAncestorElements((element) {
      if (finder.evaluate().contains(element)) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  /// One row whose file has no local copy and one whose byte-exact `.opus`
  /// makes the row say「已下载」.
  testWidgets('device row actions stay painted and announced without hover', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();

    final pendingFile = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final savedFile = OfflineFileEntry(fileId: 1700000001, sizeBytes: 160);
    final directory = Directory.systemTemp.createTempSync(
      'device_row_actions_',
    );
    addTearDown(() {
      try {
        directory.deleteSync(recursive: true);
      } catch (_) {}
    });
    // 160 bytes of manifest = 8 Opus frames = the byte-exact `.opus` length.
    final savedPath = (File(
      '${directory.path}/${savedFile.fileId}.opus',
    )..writeAsBytesSync(opusPayload(8))).path;
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [pendingFile, savedFile]
      ..exportedPaths = [savedPath]
      ..localPathsByFileId[savedFile.fileId] = savedPath;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 2);

    // No opacity layer survives: an invisible hit target is exactly what the
    // old row shipped.
    for (final file in [pendingFile, savedFile]) {
      expect(
        find.descendant(
          of: deviceRow(file.fileId),
          matching: find.byType(AnimatedOpacity),
        ),
        findsNothing,
        reason: '设备行不应再有透明操作层',
      );
    }

    final download = find.byTooltip('通过蓝牙下载');
    final downloadButton = find.descendant(
      of: deviceRow(pendingFile.fileId),
      matching: iconButton('通过蓝牙下载'),
    );
    final delete = find.descendant(
      of: deviceRow(pendingFile.fileId),
      matching: find.byTooltip('在设备上删除'),
    );
    final deleteButton = find.descendant(
      of: deviceRow(pendingFile.fileId),
      matching: iconButton('在设备上删除'),
    );
    expect(download, findsOneWidget);
    expect(downloadButton, findsOneWidget);
    expect(delete, findsOneWidget);
    expect(deleteButton, findsOneWidget);
    expect(tester.widget<IconButton>(downloadButton).onPressed, isNotNull);
    expect(tester.widget<IconButton>(deleteButton).onPressed, isNotNull);
    // Enabled delete keeps the destructive colour; the muted-disabled case is
    // covered below.
    expect(
      (tester.widget<IconButton>(deleteButton).icon as Icon).color,
      AppColors.danger,
    );

    // `find.byTooltip` resolves to the RawTooltip's `Semantics(tooltip:)`; the
    // IconButton wrapper contributes button/enabled. A semantics-label finder
    // would only compare `SemanticsNode.label` and miss the tooltip.
    final downloadData = tester.getSemantics(download).getSemanticsData();
    expect(downloadData.tooltip, '通过蓝牙下载');
    expect(downloadData.flagsCollection.isButton, isTrue);
    expect(downloadData.flagsCollection.isEnabled, Tristate.isTrue);

    final deleteData = tester.getSemantics(delete).getSemanticsData();
    expect(deleteData.tooltip, '在设备上删除');
    expect(deleteData.flagsCollection.isButton, isTrue);
    expect(deleteData.flagsCollection.isEnabled, Tristate.isTrue);

    final pendingActions = actionNodes(
      tester.getSemantics(rowSemantics(pendingFile.fileId)),
    );
    expect(
      pendingActions.length,
      2,
      reason: '非 hasLocal 设备行应有下载与删除两个动作节点',
    );
    expect(
      pendingActions.map((data) => data.tooltip),
      containsAll(<String>['通过蓝牙下载', '在设备上删除']),
    );

    // hasLocal: the row label already says「已下载」, so the disabled download
    // button is excluded from semantics instead of adding a second stop.
    final savedRowNode = tester.getSemantics(
      rowSemantics(savedFile.fileId),
    );
    final savedRow = savedRowNode.getSemanticsData();
    expect('已下载'.allMatches(savedRow.label).length, 1);
    expect(savedRow.label, contains('已下载'));

    final savedActions = actionNodes(savedRowNode);
    expect(
      savedActions.length,
      1,
      reason: '已下载行只保留删除这一个动作节点',
    );
    expect(savedActions.single.tooltip, '在设备上删除');
    expect(
      descendantSemantics(
        savedRowNode,
      ).where((data) => data.tooltip == '已下载'),
      isEmpty,
      reason: '已下载按钮已被 ExcludeSemantics 移出语义树',
    );
    // The same claim over the whole rendered semantics tree: no stop, in any
    // row, is announced with the disabled button's tooltip.
    final tooltipStops = tester.semantics
        .simulatedAccessibilityTraversal()
        .where((node) => node.getSemanticsData().tooltip == '已下载');
    expect(tooltipStops, isEmpty, reason: '已下载不得成为独立语义停靠点');

    // The disabled button still exists for pointer users/tests, but it no
    // longer owns a semantics node: lookup resolves to the row instead.
    final savedDownload = iconButton('已下载');
    expect(savedDownload, findsOneWidget);
    expect(tester.widget<IconButton>(savedDownload).onPressed, isNull);
    final savedDownloadNode = tester.getSemantics(savedDownload);
    final savedDownloadData = savedDownloadNode.getSemanticsData();
    expect(savedDownloadData.tooltip, isEmpty);
    expect(savedDownloadData.label, savedRow.label);
    expect(savedDownloadNode, same(savedRowNode));

    handle.dispose();
  });

  testWidgets('Tab reaches the download action and Space starts the pull', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();

    final file = OfflineFileEntry(fileId: 1700000010, sizeBytes: 160);
    final c = _KeyboardDownloadController()
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 1);

    final row = find.byKey(ValueKey('device-recording-row-${file.fileId}'));
    final download = find.descendant(
      of: deviceRow(file.fileId),
      matching: iconButton('通过蓝牙下载'),
    );

    // The device tab leaves focus on the search/sort/select stops first; a
    // bounded Tab loop is honest about them instead of a fixed count.
    int? rowStop;
    int? downloadStop;
    for (var i = 0; i < 40; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      if (rowStop == null &&
          !focusWithin(download) &&
          focusWithin(row)) {
        rowStop = i;
      }
      if (focusWithin(download)) {
        downloadStop = i;
        break;
      }
    }
    expect(rowStop, isNotNull, reason: 'Tab 必须先到达设备行本身');
    expect(downloadStop, isNotNull, reason: 'Tab 必须能到达「通过蓝牙下载」');
    expect(rowStop, lessThan(downloadStop!));

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.downloadingFileId, file.fileId);

    handle.dispose();
  });

  testWidgets('Tab order is row, download, delete without a pointer', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000011, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 1);

    final row = find.byKey(ValueKey('device-recording-row-${file.fileId}'));
    final download = find.descendant(
      of: deviceRow(file.fileId),
      matching: iconButton('通过蓝牙下载'),
    );
    final delete = find.descendant(
      of: deviceRow(file.fileId),
      matching: iconButton('在设备上删除'),
    );

    // Nothing is activated here, so the next stop after the download button is
    // the delete button; record each first landing to prove the order.
    int? rowStop;
    int? downloadStop;
    int? deleteStop;
    for (var i = 0; i < 40; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      if (rowStop == null &&
          !focusWithin(download) &&
          !focusWithin(delete) &&
          focusWithin(row)) {
        rowStop = i;
      }
      if (downloadStop == null && focusWithin(download)) {
        downloadStop = i;
      }
      if (focusWithin(delete)) {
        deleteStop = i;
        break;
      }
    }
    expect(rowStop, isNotNull, reason: 'Tab 必须先到达设备行本身');
    expect(downloadStop, isNotNull, reason: 'Tab 必须先到达下载');
    expect(deleteStop, isNotNull, reason: 'Tab 必须能到达「在设备上删除」');
    expect(rowStop, lessThan(downloadStop!));
    expect(downloadStop, lessThan(deleteStop!));
  });

  testWidgets('a disabled delete action is muted instead of danger red', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final file = OfflineFileEntry(fileId: 1700000020, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      // A busy window closes every row mutation; the icon must look disabled.
      ..phase = AppPhase.busy
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 1);

    final buttons = iconButton('在设备上删除');
    expect(buttons, findsOneWidget);
    final button = tester.widget<IconButton>(buttons);
    expect(button.onPressed, isNull);
    expect((button.icon as Icon).color, AppColors.iconMuted);

    // The disabled state is announced too, not only painted.
    final data = tester
        .getSemantics(find.byTooltip('在设备上删除'))
        .getSemanticsData();
    expect(data.tooltip, '在设备上删除');
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.flagsCollection.isEnabled, Tristate.isFalse);

    // A visible destructive icon must never claim clickability it does not
    // have: no「danger icon + null onPressed」pair anywhere in the tree.
    for (final element in buttons.evaluate()) {
      final candidate = element.widget as IconButton;
      final icon = candidate.icon;
      if (icon is Icon && candidate.onPressed == null) {
        expect(
          icon.color,
          isNot(AppColors.danger),
          reason: '禁用删除不能保留 danger 图标',
        );
      }
    }

    handle.dispose();
  });
}

/// Records the download request without touching BLE.
class _KeyboardDownloadController extends RecorderController {
  _KeyboardDownloadController() : super(loadPersistedState: false);

  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadingFileId = file.fileId;
    notifyListeners();
  }
}
