// Library and device-list interaction walkthrough: row focus and keyboard
// entry points, list-scoped shortcuts, device header bounds, tooltips,
// narrow/large-text layout, copy and motion safeguards.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));
  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));
  Finder selectToggle(String tab) => find.byKey(ValueKey('$tab-select-toggle'));

  Checkbox checkboxIn(WidgetTester tester, Finder rowFinder) =>
      tester.widget<Checkbox>(
        find.descendant(of: rowFinder, matching: find.byType(Checkbox)),
      );

  InkWell inkWellIn(WidgetTester tester, Finder rowFinder) =>
      tester.widget<InkWell>(rowFinder);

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

  Future<void> tabUntil(
    WidgetTester tester,
    Finder target, {
    required String description,
    int maxTabs = 80,
  }) async {
    for (var attempt = 0; attempt < maxTabs; attempt++) {
      if (focusWithin(target)) return;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    fail('Tab could not focus $description');
  }

  /// Focuses a row's own InkWell. When the implementation does not expose a
  /// row focus node yet, falls back to keyboard traversal so behaviour checks
  /// can still exercise the key path and fail on the intended assertion.
  Future<void> focusRow(
    WidgetTester tester,
    Finder rowFinder, {
    String description = 'row',
  }) async {
    final ink = inkWellIn(tester, rowFinder);
    final node = ink.focusNode;
    if (node != null) {
      node.requestFocus();
      await tester.pump();
      expect(
        node.hasPrimaryFocus,
        isTrue,
        reason: '$description focusNode must own primary focus',
      );
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tabUntil(
      tester,
      rowFinder,
      description: description,
      maxTabs: 90,
    );
  }

  /// Requires the row to expose its own focus node and focuses it directly.
  Future<FocusNode> focusRowStrict(
    WidgetTester tester,
    Finder rowFinder, {
    String description = 'row',
  }) async {
    final ink = inkWellIn(tester, rowFinder);
    final node = ink.focusNode;
    expect(
      node,
      isNotNull,
      reason: '$description must pass its own focusNode to InkWell',
    );
    node!.requestFocus();
    await tester.pump();
    expect(node.hasPrimaryFocus, isTrue);
    return node;
  }

  Future<void> sendMetaShortcut(
    WidgetTester tester,
    LogicalKeyboardKey key,
  ) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
  }

  Future<void> sendShiftF10(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.f10);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
  }

  Future<void> closeMenu(WidgetTester tester) async {
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
  }

  void expectLocalMenuItems(String path) {
    for (final suffix in const ['select', 'play', 'rename', 'share', 'delete']) {
      expect(
        find.byKey(ValueKey('local-row-menu-$path-$suffix')),
        findsOneWidget,
        reason: 'local context menu item $suffix',
      );
    }
    if (Platform.isMacOS) {
      expect(
        find.byKey(ValueKey('local-row-menu-$path-reveal')),
        findsOneWidget,
      );
    }
  }

  void expectDeviceMenuItems(int id) {
    for (final suffix in const ['-select', '', '-delete', '-rename']) {
      expect(
        find.byKey(ValueKey('device-row-menu-$id$suffix')),
        findsOneWidget,
        reason: 'device context menu item "${suffix.isEmpty ? 'download' : suffix}"',
      );
    }
  }

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
    bool disableAnimations = false,
    ValueChanged<RecordingReference>? onSelect,
    Future<void> Function(String path)? revealInFinder,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: disableAnimations,
            ),
            child: child!,
          ),
          home: Scaffold(
            body: FilesBody(
              onSelect: onSelect,
              revealInFinder: revealInFinder,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> pumpShell(
    WidgetTester tester,
    RecorderController controller, {
    required Size size,
    required double scale,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const AppShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openDeviceTab(WidgetTester tester, int count) async {
    await tester.tap(find.text('设备端 ($count)'));
    await tester.pumpAndSettle();
  }

  Future<void> unmountToSettle(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  Future<void> openWifiSheet(
    WidgetTester tester,
    _JoinWalkController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
    bool disableAnimations = false,
  }) async {
    await pumpFiles(
      tester,
      controller,
      size: size,
      scale: scale,
      disableAnimations: disableAnimations,
    );
    await openDeviceTab(tester, 1);
    await tester.tap(find.text('通过 Wi-Fi 下载全部'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  bool isAccentEnabled(WidgetTester tester, Finder finder) {
    final widget = tester.widget(finder);
    if (widget is AccentButton) return widget.onPressed != null;
    if (widget is ButtonStyleButton) return widget.onPressed != null;
    fail('unsupported button widget ${widget.runtimeType}');
  }

  // ── Local row focus and keyboard entry ────────────────────────────────

  testWidgets('local row tap and long press focus the row; locked rows stay disabled', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    final c = _WalkController()..exportedPaths = [alpha];
    final selected = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: selected.add);

    await tester.tap(row(alpha));
    await tester.pump();
    expect(selected, hasLength(1));
    expect(selected.single.path, alpha);
    final ink = inkWellIn(tester, row(alpha));
    expect(ink.focusNode, isNotNull, reason: 'tap must focus the row');
    expect(ink.focusNode!.hasPrimaryFocus, isTrue);
    expect(find.byKey(const ValueKey('recording-selection-toolbar')), findsNothing);

    await tester.longPress(row(alpha));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(checkboxIn(tester, row(alpha)).value, isTrue);
    final afterLong = inkWellIn(tester, row(alpha));
    expect(afterLong.focusNode, isNotNull);
    expect(afterLong.focusNode!.hasPrimaryFocus, isTrue);

    // A locked row enters selection mode with disabled callbacks; wrapping the
    // callbacks must preserve their null identity.
    const locked = '/tmp/1783917052_Locked.wav';
    final lockedController = _WalkController()
      ..exportedPaths = [locked]
      ..lockedLocalPaths.add(locked);
    addTearDown(lockedController.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, lockedController, onSelect: selected.add);
    expect(inkWellIn(tester, row(locked)).onLongPress, isNull);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(checkboxIn(tester, row(locked)).onChanged, isNull);
    expect(inkWellIn(tester, row(locked)).onTap, isNull);
    expect(inkWellIn(tester, row(locked)).onLongPress, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local row keyboard plays, opens, renames and opens its context menu', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _WalkController()..exportedPaths = [path];
    final opened = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: opened.add);

    await focusRow(tester, row(path), description: 'local row');

    // Space toggles playback and ignores key repeats.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.played, [path]);
    expect(c.playingPath, path);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.played, [path], reason: 'key repeat must not re-trigger play');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.played, [path]);
    expect(find.byKey(const ValueKey('recording-selection-toolbar')), findsNothing);

    // Command+Down follows the existing detail-open path without selecting.
    await focusRow(tester, row(path), description: 'local row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.arrowDown);
    expect(opened, hasLength(1));
    expect(opened.single.path, path);
    expect(find.byKey(const ValueKey('recording-selection-toolbar')), findsNothing);

    // Return opens the rename dialog; cancel leaves the row untouched.
    await focusRow(tester, row(path), description: 'local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsNothing);
    expect(c.renameCalls, isEmpty);

    // The numpad Enter key takes the same rename path.
    await focusRow(tester, row(path), description: 'local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // ContextMenu and Shift+F10 open the same row menu as secondary click.
    await focusRow(tester, row(path), description: 'local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    await tester.pumpAndSettle();
    expectLocalMenuItems(path);
    await closeMenu(tester);

    await focusRow(tester, row(path), description: 'local row');
    await sendShiftF10(tester);
    await tester.pumpAndSettle();
    expectLocalMenuItems(path);
    await closeMenu(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local row Space consumes locked and encrypted rows without action', (
    tester,
  ) async {
    const raw = '/tmp/1783917052_EncryptedRaw.opus.bin';
    const locked = '/tmp/1783917051_Locked.wav';
    final c = _WalkController()
      ..exportedPaths = [raw, locked]
      ..lockedLocalPaths.add(locked);
    final opened = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: opened.add);

    await focusRow(tester, row(raw), description: 'encrypted local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.played, isEmpty);
    expect(opened, isEmpty);
    expect(find.text('重命名录音'), findsNothing);
    expect(focusWithin(row(raw)), isTrue, reason: 'Space is consumed on the row');

    await focusRowStrict(tester, row(locked), description: 'locked local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.played, isEmpty);
    expect(opened, isEmpty);
    expect(find.text('重命名录音'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local row selection mode toggles selection and ignores Command+Down', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _WalkController()..exportedPaths = [path];
    final opened = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: opened.add);

    await tester.longPress(row(path));
    await tester.pump();
    expect(checkboxIn(tester, row(path)).value, isTrue);
    await focusRowStrict(tester, row(path), description: 'selected local row');

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(checkboxIn(tester, row(path)).value, isFalse);
    expect(c.played, isEmpty);
    expect(opened, isEmpty);
    expect(find.text('重命名录音'), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(checkboxIn(tester, row(path)).value, isTrue);
    expect(c.played, isEmpty);
    expect(opened, isEmpty);
    expect(find.text('重命名录音'), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pump();
    expect(checkboxIn(tester, row(path)).value, isFalse);

    await sendMetaShortcut(tester, LogicalKeyboardKey.arrowDown);
    expect(checkboxIn(tester, row(path)).value, isFalse);
    expect(opened, isEmpty);
    expect(find.text('重命名录音'), findsNothing);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('local row context menu Select replaces a multi-item selection', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = _WalkController()..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.longPress(row(alpha));
    await tester.pump();
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await focusRowStrict(tester, row(beta), description: 'second local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    await tester.pumpAndSettle();
    expectLocalMenuItems(beta);
    await tester.tap(find.byKey(ValueKey('local-row-menu-$beta-select')));
    await tester.pumpAndSettle();

    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(alpha)).value, isFalse);
    expect(checkboxIn(tester, row(beta)).value, isTrue);
    expect(tester.takeException(), isNull);
  });

  // ── Device row focus and keyboard entry ───────────────────────────────

  testWidgets('device row tap and long press focus; long press still enters selection', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..files = [file];
    final opened = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: opened.add);
    await openDeviceTab(tester, 1);

    await tester.tap(deviceRow(file.fileId));
    await tester.pump();
    expect(opened, hasLength(1));
    expect(opened.single.fileId, file.fileId);
    final afterTap = inkWellIn(tester, deviceRow(file.fileId));
    expect(afterTap.focusNode, isNotNull, reason: 'tap must focus the device row');
    expect(afterTap.focusNode!.hasPrimaryFocus, isTrue);

    await tester.longPress(deviceRow(file.fileId));
    await tester.pumpAndSettle();
    expect(c.selecting, isTrue);
    expect(c.selectedFileIds, {file.fileId});
    final afterLong = inkWellIn(tester, deviceRow(file.fileId));
    expect(afterLong.focusNode, isNotNull);
    expect(afterLong.focusNode!.hasPrimaryFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device row keyboard delegates Space/Return and handles Command+Down and menus', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..files = [file];
    final opened = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: opened.add);
    await openDeviceTab(tester, 1);

    await focusRow(tester, deviceRow(file.fileId), description: 'device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(opened, hasLength(1), reason: 'Space stays an InkWell activation');

    await focusRow(tester, deviceRow(file.fileId), description: 'device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(opened, hasLength(2), reason: 'Return stays an InkWell activation');

    await focusRow(tester, deviceRow(file.fileId), description: 'device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pump();
    expect(opened, hasLength(3));

    await focusRow(tester, deviceRow(file.fileId), description: 'device row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.arrowDown);
    expect(opened, hasLength(4));
    expect(c.selecting, isFalse);

    await focusRow(tester, deviceRow(file.fileId), description: 'device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    await tester.pumpAndSettle();
    expectDeviceMenuItems(file.fileId);
    await closeMenu(tester);

    await focusRow(tester, deviceRow(file.fileId), description: 'device row');
    await sendShiftF10(tester);
    await tester.pumpAndSettle();
    expectDeviceMenuItems(file.fileId);
    await closeMenu(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device row selection mode toggles only and ignores Command+Down', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..files = [file]
      ..selecting = true;
    final opened = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: opened.add);
    await openDeviceTab(tester, 1);

    await focusRowStrict(tester, deviceRow(file.fileId), description: 'selected device row');

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.selectedFileIds, {file.fileId});
    expect(opened, isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(c.selectedFileIds, isEmpty);
    expect(opened, isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pump();
    expect(c.selectedFileIds, {file.fileId});

    await sendMetaShortcut(tester, LogicalKeyboardKey.arrowDown);
    expect(c.selectedFileIds, {file.fileId});
    expect(opened, isEmpty);
    expect(c.downloadCalls, 0);
    expect(find.text('下载录音'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('busy and locked device rows keep null callbacks and consume Space/Return', (
    tester,
  ) async {
    final busyFile = OfflineFileEntry(fileId: 1700000010, sizeBytes: 160);
    final busy = _WalkController()
      ..connected = true
      ..files = [busyFile]
      ..phase = AppPhase.busy
      ..selecting = true;
    busy.selectedFileIds.add(busyFile.fileId);
    final opened = <RecordingReference>[];
    addTearDown(busy.dispose);
    await pumpFiles(tester, busy, onSelect: opened.add);
    await openDeviceTab(tester, 1);

    final busyInk = inkWellIn(tester, deviceRow(busyFile.fileId));
    expect(busyInk.onTap, isNull);
    expect(busyInk.onLongPress, isNull);
    await focusRowStrict(tester, deviceRow(busyFile.fileId), description: 'busy device row');
    for (final key in const [
      LogicalKeyboardKey.space,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.numpadEnter,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(busy.selectedFileIds, {busyFile.fileId});
      expect(opened, isEmpty);
    }
    await sendMetaShortcut(tester, LogicalKeyboardKey.arrowDown);
    expect(busy.selectedFileIds, {busyFile.fileId});
    expect(opened, isEmpty);

    final lockedFile = OfflineFileEntry(fileId: 1700000020, sizeBytes: 160);
    final locked = _WalkController()
      ..connected = true
      ..files = [lockedFile]
      ..selecting = true;
    locked.lockedDeviceIds.add(lockedFile.fileId);
    locked.selectedFileIds.add(lockedFile.fileId);
    addTearDown(locked.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, locked, onSelect: opened.add);
    await openDeviceTab(tester, 1);

    final lockedInk = inkWellIn(tester, deviceRow(lockedFile.fileId));
    expect(lockedInk.onTap, isNull);
    expect(lockedInk.onLongPress, isNull);
    await focusRowStrict(tester, deviceRow(lockedFile.fileId), description: 'locked device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(locked.selectedFileIds, {lockedFile.fileId});
    expect(opened, isEmpty);
    expect(locked.downloadCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device row semantics exposes the custom context menu action', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final file = OfflineFileEntry(fileId: 1700000030, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 1);

    final rowSemantics = find.byKey(
      ValueKey('device-row-semantics-${file.fileId}'),
    );
    final data = tester.getSemantics(rowSemantics).getSemanticsData();
    final actionIds = data.customSemanticsActionIds;
    expect(actionIds, isNotNull);
    final menuAction = actionIds!
        .map(CustomSemanticsAction.getAction)
        .whereType<CustomSemanticsAction>()
        .firstWhere((action) => action.label == '操作菜单');
    tester.semantics.customAction(
      find.semantics.byLabel(data.label),
      menuAction,
    );
    await tester.pumpAndSettle();
    expectDeviceMenuItems(file.fileId);
    await closeMenu(tester);

    // The title Tooltip stays out of the row semantics so the row label is
    // not duplicated.
    final titleFinder = find.descendant(
      of: deviceRow(file.fileId),
      matching: find.text(file.title),
    );
    final tooltip = tester.widget<Tooltip>(
      find.ancestor(of: titleFinder, matching: find.byType(Tooltip)),
    );
    expect(tooltip.message, file.title);
    expect(tooltip.triggerMode, TooltipTriggerMode.manual);
    expect(tooltip.excludeFromSemantics, isTrue);
    expect(find.bySemanticsLabel(file.title), findsNothing);
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  // ── List-scoped keyboard shortcuts ────────────────────────────────────

  testWidgets('local list Escape exits selection and Delete/Backspace delete selected rows', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = _WalkController()..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await focusRow(tester, row(alpha), description: 'local row for Escape');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(c.exportedPaths, [alpha, beta]);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    await focusRow(tester, row(alpha), description: 'local row for Delete');
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.text('删除所选录音？'), findsOneWidget);
    expect(find.textContaining('其中 '), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.localDeletes, isEmpty);

    await focusRow(tester, row(alpha), description: 'local row for Backspace');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(find.text('删除所选录音？'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(c.localDeletes, hasLength(1));
    expect(c.localDeletes.single.toSet(), {alpha, beta});
    expect(c.exportedPaths, isEmpty);
    expect(row(alpha), findsNothing);
    expect(row(beta), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local list Delete forwards the hidden selection count and suffix', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = _WalkController()..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      'Alpha',
    );
    await tester.pump();
    expect(row(alpha), findsOneWidget);
    expect(row(beta), findsNothing);
    expect(
      find.byKey(const ValueKey('local-hidden-selection')),
      findsOneWidget,
    );

    await focusRow(tester, row(alpha), description: 'filtered local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(
      find.text(
        '将永久删除所选的 2 个本地录音，以及对应的文字稿/说话人姓名/翻译；'
        '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。\n'
        '其中 1 项不在当前搜索结果中，已一并选中。',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.localDeletes, isEmpty);

    await focusRow(tester, row(alpha), description: 'filtered local row');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(c.localDeletes, hasLength(1));
    expect(c.localDeletes.single.toSet(), {alpha, beta});
    expect(c.exportedPaths, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local list Delete respects saving, deleting, renaming and locked guards', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final deleting = _WalkController()
      ..exportedPaths = [path]
      ..localDeleteGate = Completer<void>();
    addTearDown(deleting.dispose);
    await pumpFiles(tester, deleting);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(path));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(deleting.localDeletes, hasLength(1));
    await focusRow(tester, row(path), description: 'row while deleting');
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);
    expect(deleting.localDeletes, hasLength(1));
    deleting.localDeleteGate!.complete();
    await tester.pumpAndSettle();
    expect(row(path), findsNothing);

    final saving = _WalkController()
      ..exportedPaths = [path]
      ..shareGate = Completer<List<String>>();
    addTearDown(saving.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, saving);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(path));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('保存所选'));
    await tester.pump();
    await focusRow(tester, row(path), description: 'row while saving');
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);
    expect(saving.localDeletes, isEmpty);
    saving.shareGate!.completeError(StateError('分享准备失败'));
    await tester.pumpAndSettle();

    final renaming = _WalkController()..exportedPaths = [path];
    addTearDown(renaming.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, renaming);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(path));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('local-rename-selected')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);
    expect(renaming.localDeletes, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);

    final locked = _WalkController()..exportedPaths = [path];
    addTearDown(locked.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, locked);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(path));
    await tester.pumpAndSettle();
    locked.lockedLocalPaths.add(path);
    locked.notifyListeners();
    await tester.pump();
    expect(
      tester.widget<IconButton>(
        find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == '删除所选',
        ),
      ).onPressed,
      isNull,
    );
    await focusRow(tester, row(path), description: 'locked selected row');
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);
    expect(locked.localDeletes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local Command+A selects visible selectable rows and replaces old selection', (
    tester,
  ) async {
    const alpha = '/tmp/1783917053_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    const lockedPath = '/tmp/1783917051_Locked.wav';
    final c = _WalkController()
      ..exportedPaths = [alpha, beta, lockedPath]
      ..lockedLocalPaths.add(lockedPath);
    final opened = <RecordingReference>[];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, onSelect: opened.add);

    await focusRow(tester, row(alpha), description: 'first local row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(checkboxIn(tester, row(alpha)).value, isTrue);
    expect(checkboxIn(tester, row(beta)).value, isTrue);
    expect(checkboxIn(tester, row(lockedPath)).value, isFalse);
    expect(checkboxIn(tester, row(lockedPath)).onChanged, isNull);
    expect(opened, isEmpty);

    // Narrowing the selection then pressing Command+A replaces it with all
    // selectable rows again.
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await focusRow(tester, row(beta), description: 'local row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(checkboxIn(tester, row(alpha)).value, isTrue);
    expect(checkboxIn(tester, row(beta)).value, isTrue);

    // With a search query active, only visible selectable rows are chosen and
    // the hidden selection is replaced.
    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      'Alpha',
    );
    await tester.pump();
    expect(row(alpha), findsOneWidget);
    expect(row(beta), findsNothing);
    await focusRow(tester, row(alpha), description: 'filtered local row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(alpha)).value, isTrue);

    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      'Beta',
    );
    await tester.pump();
    expect(row(beta), findsOneWidget);
    expect(row(alpha), findsNothing);
    await focusRow(tester, row(beta), description: 'filtered local row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(beta)).value, isTrue);
    expect(opened, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local Command+A over an empty selectable set only consumes the key', (
    tester,
  ) async {
    const lockedPath = '/tmp/1783917051_Locked.wav';
    final c = _WalkController()
      ..exportedPaths = [lockedPath]
      ..lockedLocalPaths.add(lockedPath);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await focusRow(tester, row(lockedPath), description: 'locked local row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: selectToggle('local'),
        matching: find.text('选择'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('device list Escape, hidden selection Delete and Command+A respect query', (
    tester,
  ) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..files = [first, second];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 2);

    // Escape exits selection while not busy.
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    await tester.tap(deviceRow(first.fileId));
    await tester.pumpAndSettle();
    expect(c.selectedFileIds, {first.fileId});
    await focusRow(tester, deviceRow(first.fileId), description: 'device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(c.selecting, isFalse);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );

    // Hidden selection: Delete uses the filtered query and deletes both ids.
    c.selecting = true;
    c.selectedFileIds
      ..clear()
      ..addAll([first.fileId, second.fileId]);
    c.notifyListeners();
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('device-recording-search')),
      '${second.fileId}',
    );
    await tester.pump();
    expect(deviceRow(second.fileId), findsOneWidget);
    expect(deviceRow(first.fileId), findsNothing);
    await focusRow(tester, deviceRow(second.fileId), description: 'filtered device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(
      find.text(
        '将删除设备上的 2 个录音；其中 2 个尚未保存到本地，删除后无法恢复。本地已保存的 0 个不受影响。\n'
        '其中 1 项不在当前搜索结果中，已一并选中。',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.deviceDeletes, isEmpty);

    await focusRow(tester, deviceRow(second.fileId), description: 'filtered device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(c.deviceDeletes, hasLength(1));
    expect(c.deviceDeletes.single.toSet(), {first.fileId, second.fileId});

    // Command+A with a query selects only the matching unlocked row and
    // replaces any old hidden selection.
    final c2 = _WalkController()
      ..connected = true
      ..files = [first, second]
      ..selecting = true;
    c2.selectedFileIds.add(first.fileId);
    addTearDown(c2.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, c2);
    await openDeviceTab(tester, 2);
    await tester.enterText(
      find.byKey(const ValueKey('device-recording-search')),
      '${second.fileId}',
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('device-hidden-selection')), findsOneWidget);
    await focusRow(tester, deviceRow(second.fileId), description: 'filtered device row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(c2.selectedFileIds, {second.fileId});
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byKey(const ValueKey('device-hidden-selection')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('switching to the device tab clears local row focus and shortcuts', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    final deviceFile = OfflineFileEntry(fileId: 1700000032, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..exportedPaths = [alpha]
      ..files = [deviceFile];
    addTearDown(c.dispose);
    final selected = <RecordingReference>[];
    await pumpFiles(tester, c, onSelect: selected.add);

    await tester.tap(row(alpha));
    await tester.pump();
    final localInk = inkWellIn(tester, row(alpha));
    expect(localInk.focusNode!.hasPrimaryFocus, isTrue);
    expect(selected, hasLength(1));
    final selectedBefore = selected.length;

    await openDeviceTab(tester, 1);
    expect(localInk.focusNode!.hasPrimaryFocus, isFalse);
    expect(localInk.focusNode!.hasFocus, isFalse);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(c.played, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(selected, hasLength(selectedBefore));

    await tester.tap(find.text('本地 (1)'));
    await tester.pumpAndSettle();
    expect(c.played, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('switching to the device tab blocks hidden local list shortcuts', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final deviceFile = OfflineFileEntry(fileId: 1700000033, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..exportedPaths = [alpha, beta]
      ..files = [deviceFile];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.pump();
    final localInk = inkWellIn(tester, row(alpha));
    expect(localInk.focusNode!.hasPrimaryFocus, isTrue);
    expect(find.text('已选 1 项'), findsOneWidget);

    await openDeviceTab(tester, 1);
    expect(localInk.focusNode!.hasPrimaryFocus, isFalse);
    expect(localInk.focusNode!.hasFocus, isFalse);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();

    expect(find.text('删除所选录音？'), findsNothing);
    expect(c.localDeletes, isEmpty);
    expect(c.played, isEmpty);
    expect(c.renameCalls, isEmpty);

    await tester.tap(find.text('本地 (2)'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(alpha)).value, isTrue);
    expect(checkboxIn(tester, row(beta)).value, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device list delete is blocked for busy, unknown, locked and deleting rows', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000200, sizeBytes: 160);

    Future<void> expectBlocked(
      String reason,
      void Function(_WalkController c) configure,
    ) async {
      final c = _WalkController()
        ..connected = true
        ..files = [file]
        ..selecting = true;
      c.selectedFileIds.add(file.fileId);
      configure(c);
      addTearDown(c.dispose);
      await unmountToSettle(tester);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await focusRowStrict(
        tester,
        deviceRow(file.fileId),
        description: 'device row ($reason)',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing, reason: reason);
      expect(c.deviceDeletes, isEmpty, reason: reason);
    }

    await expectBlocked('busy phase', (c) => c.phase = AppPhase.busy);
    await expectBlocked('unknown take', (c) => c.unknownTakeFlag = true);
    await expectBlocked(
      'locked row',
      (c) => c.lockedDeviceIds.add(file.fileId),
    );
    await expectBlocked(
      'deleting row',
      (c) => c.deletingDeviceFileIds.add(file.fileId),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('device list Escape is blocked while busy', (tester) async {
    final file = OfflineFileEntry(fileId: 1700000210, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..files = [file]
      ..phase = AppPhase.busy
      ..selecting = true;
    c.selectedFileIds.add(file.fileId);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 1);
    await focusRowStrict(tester, deviceRow(file.fileId), description: 'busy device row');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(c.selecting, isTrue);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('device Command+A excludes locked rows and enters selection only when non-empty', (
    tester,
  ) async {
    final lockedFile = OfflineFileEntry(fileId: 1700000220, sizeBytes: 160);
    final c = _WalkController()
      ..connected = true
      ..files = [lockedFile];
    c.lockedDeviceIds.add(lockedFile.fileId);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 1);
    await focusRow(tester, deviceRow(lockedFile.fileId), description: 'locked device row');
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(c.selecting, isFalse);
    expect(c.selectedFileIds, isEmpty);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  // ── Editing and toolbar focus priority ────────────────────────────────

  testWidgets('search field keeps Backspace and Command+A for text editing', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = _WalkController()..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final search = find.byKey(const ValueKey('local-recording-search'));
    await tester.tap(search);
    await tester.enterText(search, 'Alpha');
    await tester.pump();
    expect(row(alpha), findsOneWidget);
    expect(row(beta), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    final field = tester.widget<TextField>(search);
    expect(field.controller!.text, 'Alph');
    expect(row(alpha), findsOneWidget);
    expect(row(beta), findsNothing);

    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    final selection = field.controller!.selection;
    expect(selection.start, 0);
    expect(selection.end, 4);
    expect(field.controller!.text, 'Alph');

    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(field.controller!.text, isEmpty);
    expect(find.byKey(const ValueKey('recording-selection-toolbar')), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.exportedPaths, [alpha, beta]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('focus on the selection toolbar never triggers list shortcuts', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = _WalkController()..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    final cancel = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '取消选择',
    );
    await tabUntil(tester, cancel, description: 'selection toolbar cancel');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);

    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.localDeletes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search field focus with a live selection leaves list shortcuts alone', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = _WalkController()..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('local-recording-search'));
    await tester.tap(search);
    await tester.enterText(search, 'Alpha');
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    await sendMetaShortcut(tester, LogicalKeyboardKey.keyA);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.localDeletes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  // ── Device header bounds ──────────────────────────────────────────────

  /// Mirrors the device header's minimum viewport in device_files_tab.dart:
  /// when the hidden-selection hint wraps to two lines at 2x, the viewport must
  /// still fit both lines plus the trailing spacing used after the header.
  double deviceHeaderMinViewport(TextScaler scaler) => math.max(
    math.max(40.0, scaler.scale(13) + 28.0),
    (scaler.scale(11) * 1.25 * 2 + AppSpacing.sm).ceil() + 1.0,
  );

  ({
    double cap,
    double headerHeight,
    double maxScrollExtent,
    double listHeight,
    double H,
  })
  measureDeviceHeader(WidgetTester tester) {
    final header = find.byKey(const ValueKey('device-header-scroll'));
    expect(header, findsOneWidget, reason: 'device header scroll must exist');
    final H = tester.getSize(find.byType(TabBarView)).height;
    final scrollable = find
        .descendant(of: header, matching: find.byType(Scrollable))
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    final list = find.byKey(
      const PageStorageKey<String>('device-recordings-scroll'),
    );
    expect(list, findsOneWidget);
    final boxes = tester.widgetList<ConstrainedBox>(
      find.ancestor(of: header, matching: find.byType(ConstrainedBox)),
    );
    final caps = [
      for (final box in boxes)
        if (box.constraints.maxHeight.isFinite) box.constraints.maxHeight,
    ];
    expect(
      caps,
      isNotEmpty,
      reason: 'device header must be bounded by a ConstrainedBox',
    );
    return (
      cap: caps.first,
      headerHeight: tester.getSize(header).height,
      maxScrollExtent: position.maxScrollExtent,
      listHeight: tester.getSize(list).height,
      H: H,
    );
  }

  void expectHeaderCap(
    WidgetTester tester,
    Finder header,
    double expectedCap,
  ) {
    final boxes = tester.widgetList<ConstrainedBox>(
      find.ancestor(of: header, matching: find.byType(ConstrainedBox)),
    );
    final caps = [
      for (final box in boxes)
        if (box.constraints.maxHeight.isFinite) box.constraints.maxHeight,
    ];
    expect(
      caps.any((value) => (value - expectedCap).abs() < 0.5),
      isTrue,
      reason: 'expected a header maxHeight of $expectedCap, got $caps',
    );
  }

  testWidgets('device header shrink-wraps and reserves rows at 900x900 1x', (
    tester,
  ) async {
    final c = _DeviceHeaderController(count: 20);
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(900, 900), scale: 1);
    await openDeviceTab(tester, 20);

    final scaler = const TextScaler.linear(1);
    final minHeaderViewport = deviceHeaderMinViewport(scaler);
    final deviceRowReserve =
        AppLayout.deviceRowHeight +
        (scaler.scale(13) - 13) * 2;
    final rowsReserve = deviceRowReserve * 2 + 1;
    expect(minHeaderViewport, 41);
    expect(deviceRowReserve, AppLayout.deviceRowHeight);
    expect(rowsReserve, 113);

    final metrics = measureDeviceHeader(tester);
    final expectedCap = math.min(
      metrics.H,
      math.max(minHeaderViewport, metrics.H - rowsReserve),
    );
    expect(expectedCap, metrics.H - rowsReserve);
    expectHeaderCap(
      tester,
      find.byKey(const ValueKey('device-header-scroll')),
      expectedCap,
    );
    expect(metrics.maxScrollExtent, 0);
    expect(metrics.headerHeight, lessThanOrEqualTo(expectedCap + 0.5));
    expect(metrics.listHeight, greaterThanOrEqualTo(rowsReserve - 0.5));
    expect(
      metrics.H - metrics.listHeight,
      closeTo(metrics.headerHeight, 0.5),
      reason: 'header shrink-wraps while the list gets the remaining height',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('device rich header scrolls at 720x560 2x with two rows reserved', (
    tester,
  ) async {
    final c = _RichHeaderController();
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(720, 560), scale: 2);
    await openDeviceTab(tester, 2);
    await tester.enterText(
      find.byKey(const ValueKey('device-recording-search')),
      '${c.files.last.fileId}',
    );
    await tester.pump();

    final scaler = const TextScaler.linear(2);
    final minHeaderViewport = deviceHeaderMinViewport(scaler);
    final deviceRowReserve =
        AppLayout.deviceRowHeight +
        (scaler.scale(13) - 13) * 2;
    final rowsReserve = deviceRowReserve * 2 + 1;
    expect(minHeaderViewport, 64);
    expect(deviceRowReserve, 82);
    expect(rowsReserve, 165);

    final metrics = measureDeviceHeader(tester);
    expect(
      metrics.H,
      greaterThanOrEqualTo(minHeaderViewport + rowsReserve),
      reason: 'fixture must keep two device rows reachable at 720x560 / 2x',
    );
    final expectedCap = math.max(
      minHeaderViewport,
      metrics.H - rowsReserve,
    );
    expectHeaderCap(
      tester,
      find.byKey(const ValueKey('device-header-scroll')),
      expectedCap,
    );
    expect(metrics.headerHeight, closeTo(expectedCap, 0.5));
    expect(metrics.listHeight, closeTo(metrics.H - expectedCap, 0.5));
    expect(metrics.listHeight, greaterThanOrEqualTo(rowsReserve - 0.5));
    expect(metrics.maxScrollExtent, greaterThan(0));

    // The header's long strips keep their full height and copy.
    final unknownBanner = tester.widget<Text>(
      find.text('录音状态待确认：请先结束录音，确认设备状态后再下载或删除设备端录音。'),
    );
    expect(unknownBanner.maxLines, isNull);
    final busyHint = tester.widget<Text>(
      find.byKey(const ValueKey('device-selection-busy-hint')),
    );
    expect(busyHint.maxLines, isNull);
    expect(
      find.byKey(const ValueKey('device-hidden-selection')),
      findsOneWidget,
    );

    final header = find.byKey(const ValueKey('device-header-scroll'));
    final scrollable = find
        .descendant(of: header, matching: find.byType(Scrollable))
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    await tester.drag(header, const Offset(0, -1200));
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0));
    expect(position.pixels, closeTo(position.maxScrollExtent, 1));
    final hiddenHint = find.byKey(const ValueKey('device-hidden-selection'));
    final hiddenRect = tester.getRect(hiddenHint);
    final headerRect = tester.getRect(header);
    expect(hiddenRect.bottom, lessThanOrEqualTo(headerRect.bottom + 0.5));
    expect(hiddenRect.top, greaterThanOrEqualTo(headerRect.top - 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('device header formula holds at 480x400 1x', (tester) async {
    final c = _DeviceHeaderController(count: 2);
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(480, 400), scale: 1);
    await openDeviceTab(tester, 2);

    final scaler = const TextScaler.linear(1);
    final minHeaderViewport = deviceHeaderMinViewport(scaler);
    final deviceRowReserve =
        AppLayout.deviceRowHeight +
        (scaler.scale(13) - 13) * 2;
    final rowsReserve = deviceRowReserve * 2 + 1;
    final metrics = measureDeviceHeader(tester);
    final expectedCap = math.min(
      metrics.H,
      math.max(minHeaderViewport, metrics.H - rowsReserve),
    );
    expectHeaderCap(
      tester,
      find.byKey(const ValueKey('device-header-scroll')),
      expectedCap,
    );
    if (metrics.H >= minHeaderViewport + rowsReserve) {
      expect(expectedCap, closeTo(metrics.H - rowsReserve, 0.5));
      expect(metrics.listHeight, greaterThanOrEqualTo(rowsReserve - 0.5));
    } else {
      expect(expectedCap, minHeaderViewport);
      expect(metrics.listHeight, closeTo(metrics.H - minHeaderViewport, 0.5));
      expect(metrics.listHeight, greaterThan(0));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('device rich header at 480x400 2x scrolls while keeping a positive list', (
    tester,
  ) async {
    final c = _RichHeaderController();
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(480, 400), scale: 2);
    await openDeviceTab(tester, 2);
    await tester.enterText(
      find.byKey(const ValueKey('device-recording-search')),
      '${c.files.last.fileId}',
    );
    await tester.pump();

    final scaler = const TextScaler.linear(2);
    final minHeaderViewport = deviceHeaderMinViewport(scaler);
    final deviceRowReserve =
        AppLayout.deviceRowHeight +
        (scaler.scale(13) - 13) * 2;
    final rowsReserve = deviceRowReserve * 2 + 1;
    final metrics = measureDeviceHeader(tester);
    final expectedCap = math.min(
      metrics.H,
      math.max(minHeaderViewport, metrics.H - rowsReserve),
    );
    expectHeaderCap(
      tester,
      find.byKey(const ValueKey('device-header-scroll')),
      expectedCap,
    );
    expect(metrics.headerHeight, closeTo(expectedCap, 0.5));
    expect(metrics.listHeight, closeTo(metrics.H - expectedCap, 0.5));
    expect(metrics.maxScrollExtent, greaterThan(0));
    if (metrics.H < minHeaderViewport + rowsReserve) {
      expect(expectedCap, minHeaderViewport);
      expect(metrics.listHeight, greaterThan(0));
    } else {
      expect(expectedCap, closeTo(metrics.H - rowsReserve, 0.5));
      expect(metrics.listHeight, greaterThanOrEqualTo(rowsReserve - 0.5));
    }

    final header = find.byKey(const ValueKey('device-header-scroll'));
    await tester.drag(header, const Offset(0, -1200));
    await tester.pumpAndSettle();
    final hiddenHint = find.byKey(const ValueKey('device-hidden-selection'));
    final hiddenRect = tester.getRect(hiddenHint);
    final headerRect = tester.getRect(header);
    expect(hiddenRect.top, greaterThanOrEqualTo(headerRect.top - 0.5));
    expect(hiddenRect.bottom, lessThanOrEqualTo(headerRect.bottom + 0.5));
    expect(tester.takeException(), isNull);
  });

  // ── Tooltips and truncation ───────────────────────────────────────────

  const sizeVariants = <(double, double)>[
    (320, 1),
    (320, 2),
    (360, 1),
    (360, 2),
    (440, 1),
    (440, 2),
  ];

  testWidgets('long Chinese local title keeps ellipsis and manual tooltip', (
    tester,
  ) async {
    final label = '超长中文录音名称' * 4;
    const fileId = 1783919001;
    final path = '/tmp/${fileId}_$label.wav';
    for (final variant in sizeVariants) {
      final width = variant.$1;
      final scale = variant.$2;
      final c = _WalkController()..exportedPaths = [path];
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        size: Size(width, 900),
        scale: scale,
      );

      final titleFinder = find.text(label);
      expect(titleFinder, findsOneWidget, reason: '$width/$scale');
      final title = tester.widget<Text>(titleFinder);
      expect(title.maxLines, scale >= 2 ? 2 : 1);
      expect(title.overflow, TextOverflow.ellipsis);
      final tooltipFinder = find.ancestor(
        of: titleFinder,
        matching: find.byType(Tooltip),
      );
      expect(tooltipFinder, findsOneWidget);
      final tooltip = tester.widget<Tooltip>(tooltipFinder);
      expect(tooltip.message, label);
      expect(tooltip.triggerMode, TooltipTriggerMode.manual);
      expect(tooltip.excludeFromSemantics, isTrue);
      final paragraph = tester.renderObject<RenderParagraph>(titleFinder);
      expect(paragraph.didExceedMaxLines, isTrue);
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('device title tooltip matches generated title across sizes', (
    tester,
  ) async {
    for (final variant in sizeVariants) {
      final width = variant.$1;
      final scale = variant.$2;
      final file = OfflineFileEntry(fileId: 1700000500, sizeBytes: 160);
      final c = _WalkController()
        ..connected = true
        ..files = [file];
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        size: Size(width, 900),
        scale: scale,
      );
      await openDeviceTab(tester, 1);
      final titleFinder = find.descendant(
        of: deviceRow(file.fileId),
        matching: find.text(file.title),
      );
      expect(titleFinder, findsOneWidget);
      final title = tester.widget<Text>(titleFinder);
      expect(title.maxLines, 2);
      expect(title.overflow, TextOverflow.ellipsis);
      final tooltipFinder = find.ancestor(
        of: titleFinder,
        matching: find.byType(Tooltip),
      );
      expect(tooltipFinder, findsOneWidget);
      final tooltip = tester.widget<Tooltip>(tooltipFinder);
      expect(tooltip.message, file.title);
      expect(tooltip.triggerMode, TooltipTriggerMode.manual);
      expect(tooltip.excludeFromSemantics, isTrue);
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('batch download title exposes the full title in a tooltip', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000600, sizeBytes: 160);
    const label = '这是一个很长很长用于验证批量下载进度标题被截断后仍可查看全文的录音名称';
    final expectedTitle = '正在下载 1/2… $label';
    for (final variant in sizeVariants) {
      final width = variant.$1;
      final scale = variant.$2;
      final c = _WalkController()
        ..connected = true
        ..files = [file]
        ..selecting = true;
      c.selectedFileIds.add(file.fileId);
      c.batchProgressValue = const BatchProgress(
        kind: BatchProgressKind.bleDownload,
        index: 1,
        total: 2,
        label: label,
        canCancel: true,
      );
      c.batchActiveValue = true;
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        size: Size(width, 900),
        scale: scale,
      );
      await openDeviceTab(tester, 1);

      final titleFinder = find.text(expectedTitle);
      expect(titleFinder, findsOneWidget, reason: '$width/$scale');
      final title = tester.widget<Text>(titleFinder);
      expect(title.maxLines, 1);
      expect(title.overflow, TextOverflow.ellipsis);
      final tooltipFinder = find.ancestor(
        of: titleFinder,
        matching: find.byType(Tooltip),
      );
      expect(tooltipFinder, findsOneWidget);
      final tooltip = tester.widget<Tooltip>(tooltipFinder);
      expect(tooltip.message, expectedTitle);
      expect(tooltip.excludeFromSemantics, isTrue);
      final paragraph = tester.renderObject<RenderParagraph>(titleFinder);
      expect(paragraph.didExceedMaxLines, isTrue);
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('export banner saved and error copy stay available through tooltips', (
    tester,
  ) async {
    const savedPaths = [
      '/tmp/exports/1783919501_非常长的中文导出文件名第一部分用于验证横幅截断.wav',
      '/tmp/exports/1783919502_非常长的中文导出文件名第二部分用于验证横幅截断.wav',
    ];
    final savedNames = savedPaths.map((path) => path.split('/').last).join(', ');
    final expectedSavedText =
        '已保存到应用 Documents/AnkerRecorder/exports\n$savedNames';
    final longError =
        '导出过程中发生了很长的错误说明，需要完整显示给用户查看具体原因与下一步。'
        '请检查设备连接、热点网络与存储空间后再次尝试，若问题仍然存在可以复制凭证手动导出并查看详细日志以确认失败环节。'
        '导出未能完成，请稍后重试。';

    for (final variant in sizeVariants) {
      final width = variant.$1;
      final scale = variant.$2;

      final saved = _WalkController()
        ..exportProgress = ExportProgress(
          phase: ExportPhase.done,
          message: '已导出 2 个文件',
          ssid: 'WiFi-test',
          password: '12345678',
          endpoint: WifiEndpoint(
            ssid: 'WiFi-test',
            password: '12345678',
            ip: '192.168.4.1',
            port: 4433,
          ),
          totalFiles: 2,
          savedPaths: savedPaths,
        )
        ..wifiExportVerified = true
        ..wifiExportSavedPaths = savedPaths;
      addTearDown(saved.dispose);
      await pumpFiles(
        tester,
        saved,
        size: Size(width, 900),
        scale: scale,
      );
      final savedFinder = find.byKey(
        const ValueKey('files-export-saved-paths'),
      );
      expect(savedFinder, findsOneWidget);
      final savedText = tester.widget<Text>(savedFinder);
      expect(savedText.data, expectedSavedText);
      expect(savedText.maxLines, 2);
      expect(savedText.overflow, TextOverflow.ellipsis);
      final savedTooltip = tester.widget<Tooltip>(
        find.ancestor(of: savedFinder, matching: find.byType(Tooltip)),
      );
      expect(savedTooltip.message, expectedSavedText);
      expect(savedTooltip.excludeFromSemantics, isTrue);
      expect(
        tester.renderObject<RenderParagraph>(savedFinder).didExceedMaxLines,
        isTrue,
        reason: 'fixture truncates saved paths at $width/$scale',
      );
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);

      final errored = _WalkController()
        ..exportProgress = ExportProgress(
          phase: ExportPhase.error,
          message: '导出未完成',
          error: longError,
        );
      addTearDown(errored.dispose);
      await pumpFiles(
        tester,
        errored,
        size: Size(width, 900),
        scale: scale,
      );
      final errorFinder = find.text(longError);
      expect(errorFinder, findsOneWidget);
      final errorText = tester.widget<Text>(errorFinder);
      expect(errorText.maxLines, 3);
      expect(errorText.overflow, TextOverflow.ellipsis);
      final errorTooltip = tester.widget<Tooltip>(
        find.ancestor(of: errorFinder, matching: find.byType(Tooltip)),
      );
      expect(errorTooltip.message, longError);
      expect(errorTooltip.excludeFromSemantics, isTrue);
      expect(
        tester.renderObject<RenderParagraph>(errorFinder).didExceedMaxLines,
        isTrue,
        reason: 'fixture truncates error copy at $width/$scale',
      );
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('Wi-Fi join rejected list wraps without truncation', (
    tester,
  ) async {
    final rejected = [
      for (var i = 1; i <= 5; i++)
        '178391960${i}_非常长的中文录音名称用于验证拒绝列表不被截断_$i.opus.bin',
    ];
    final expected = '未通过完整性校验：${rejected.join('、')}';
    for (final variant in const [(320.0, 2.0), (360.0, 1.0), (440.0, 1.0)]) {
      final width = variant.$1;
      final scale = variant.$2;
      final c = _JoinWalkController();
      c.wifiExportRejectedPaths = rejected;
      addTearDown(c.dispose);
      await openWifiSheet(
        tester,
        c,
        size: Size(width, 900),
        scale: scale,
      );

      final finder = find.byKey(const ValueKey('wifi-export-rejected'));
      expect(finder, findsOneWidget);
      final text = tester.widget<Text>(finder);
      expect(text.data, expected);
      expect(text.maxLines, isNull);
      expect(text.overflow, isNot(TextOverflow.ellipsis));
      expect(
        tester.renderObject<RenderParagraph>(finder).didExceedMaxLines,
        isFalse,
      );
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  // ── Copy tooltips ─────────────────────────────────────────────────────

  testWidgets('credential rows expose named copy tooltips and copy their values', (
    tester,
  ) async {
    final c = _JoinWalkController();
    addTearDown(c.dispose);
    await openWifiSheet(tester, c);

    expect(find.byTooltip('复制 SSID'), findsOneWidget);
    expect(find.byTooltip('复制密码'), findsOneWidget);
    expect(find.byTooltip('复制端点'), findsOneWidget);
    expect(find.byTooltip('复制'), findsNothing);

    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await tester.tap(find.byTooltip('复制 SSID'));
    await tester.pump();
    expect(copied, ['WiFi-test']);
    expect(find.text('已复制 SSID'), findsOneWidget);

    await tester.tap(find.byTooltip('复制密码'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(copied, ['WiFi-test', '12345678']);
    expect(find.text('已复制 密码'), findsOneWidget);

    await tester.tap(find.byTooltip('复制端点'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(copied, ['WiFi-test', '12345678', '192.168.4.1:4433']);
    expect(find.text('已复制 端点'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await unmountToSettle(tester);
  });

  // ── Copy updates and error messages ───────────────────────────────────

  testWidgets('all-failed batch rename shows the failed-item counter', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('walk_rename_');
    addTearDown(() {
      try {
        directory.deleteSync(recursive: true);
      } catch (_) {}
    });
    final first = File(p.join(directory.path, '1783919701_Alpha.wav'))
      ..writeAsBytesSync(const [0, 0]);
    final second = File(p.join(directory.path, '1783919702_Beta.wav'))
      ..writeAsBytesSync(const [0, 0]);
    final c = _WalkController()
      ..exportedPaths = [first.path, second.path]
      ..renameOutcome = BatchRenameOutcome(
        renamed: 0,
        unchanged: 0,
        failed: [
          BatchRenameFailure(
            path: first.path,
            label: 'Alpha Two',
            reason: '录音正在使用',
          ),
          BatchRenameFailure(
            path: second.path,
            label: 'Beta Two',
            reason: '录音正在使用',
          ),
        ],
        newPaths: const [],
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(first.path));
    await tester.tap(row(second.path));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('local-rename-selected')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-${first.path}')),
      'Alpha Two',
    );
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-${second.path}')),
      'Beta Two',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('batch-rename-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-result')), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(find.text('2 个重命名失败'), findsOneWidget);
    expect(find.text('已重命名 0 段录音'), findsNothing);
    expect(find.text('2 段重命名失败'), findsNothing);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(c.renameCalls, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('local single and batch share show actionable preparation copy', (
    tester,
  ) async {
    const alpha = '/tmp/1783919801_Alpha.wav';
    const beta = '/tmp/1783919802_Beta.wav';
    final single = _WalkController()
      ..exportedPaths = [alpha]
      ..shareError = const LocalSharePreparationException(['a', 'b']);
    addTearDown(single.dispose);
    await pumpFiles(tester, single);
    await tester.tap(row(alpha), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('local-row-menu-$alpha-share')));
    await tester.pumpAndSettle();
    expect(
      find.text('无法分享：2 个文件无法导出，请检查文件后重试'),
      findsOneWidget,
    );
    expect(row(alpha), findsOneWidget);

    final batch = _WalkController()
      ..exportedPaths = [alpha, beta]
      ..shareError = const LocalSharePreparationException(['a']);
    addTearDown(batch.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, batch);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('保存所选'));
    await tester.pumpAndSettle();
    expect(
      find.text('无法分享：1 个文件无法导出，请检查文件后重试'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('generic share failures keep the existing fallback copy', (
    tester,
  ) async {
    const alpha = '/tmp/1783919811_Alpha.wav';
    const beta = '/tmp/1783919812_Beta.wav';
    final single = _WalkController()
      ..exportedPaths = [alpha]
      ..shareError = StateError('boom');
    addTearDown(single.dispose);
    await pumpFiles(tester, single);
    await tester.tap(row(alpha), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('local-row-menu-$alpha-share')));
    await tester.pumpAndSettle();
    expect(find.text('无法打开分享菜单，请重试'), findsOneWidget);

    final batch = _WalkController()
      ..exportedPaths = [alpha, beta]
      ..shareError = StateError('boom');
    addTearDown(batch.dispose);
    await unmountToSettle(tester);
    await pumpFiles(tester, batch);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('保存所选'));
    await tester.pumpAndSettle();
    expect(find.text('无法打开分享菜单，请重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // ── Wi-Fi join sheet narrow layout and badges ─────────────────────────

  testWidgets('Wi-Fi join step badges grow with text scale without overflow', (
    tester,
  ) async {
    for (final scale in const [1.0, 2.0]) {
      final c = _JoinWalkController();
      addTearDown(c.dispose);
      await openWifiSheet(
        tester,
        c,
        size: const Size(390, 900),
        scale: scale,
      );
      final title = find.text('设备已应答热点（IP 已就绪）');
      expect(title, findsOneWidget);
      final row = find.ancestor(of: title, matching: find.byType(Row)).first;
      final badge = find.descendant(
        of: row,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.decoration is BoxDecoration &&
              (widget.decoration! as BoxDecoration).shape == BoxShape.circle,
        ),
      );
      expect(badge, findsOneWidget, reason: 'step badge at ${scale}x');
      final expected = math.max(
        22.0,
        TextScaler.linear(scale).scale(11) + 10.0,
      );
      expect(tester.getSize(badge).width, closeTo(expected, 0.5));
      expect(tester.getSize(badge).height, closeTo(expected, 0.5));
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('Wi-Fi join buttons stack on narrow or large text and stay in a row otherwise', (
    tester,
  ) async {
    final stacked = [
      (const Size(320, 900), 1.0),
      (const Size(360, 900), 1.0),
      (const Size(440, 900), 2.0),
    ];
    final rowVariants = [(const Size(440, 900), 1.0)];

    Future<({Rect first, Rect second})> openButtons(
      Size size,
      double scale,
    ) async {
      final c = _JoinWalkController();
      addTearDown(c.dispose);
      await openWifiSheet(tester, c, size: size, scale: scale);
      final firstButton = find.widgetWithText(AccentButton, '打开 Wi‑Fi 设置');
      final secondButton = find.widgetWithText(AccentButton, '复制凭证');
      expect(firstButton, findsOneWidget);
      expect(secondButton, findsOneWidget);
      expect(isAccentEnabled(tester, firstButton), isTrue);
      expect(isAccentEnabled(tester, secondButton), isTrue);
      return (
        first: tester.getRect(firstButton),
        second: tester.getRect(secondButton),
      );
    }

    for (final variant in stacked) {
      final rects = await openButtons(variant.$1, variant.$2);
      expect(
        rects.first.bottom,
        lessThanOrEqualTo(rects.second.top + 0.5),
        reason: 'buttons stack at ${variant.$1} / ${variant.$2}x',
      );
      expect(
        rects.first.width,
        closeTo(rects.second.width, 0.5),
        reason: 'stacked buttons stretch equally',
      );
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }

    for (final variant in rowVariants) {
      final c = _JoinWalkController();
      addTearDown(c.dispose);
      await openWifiSheet(
        tester,
        c,
        size: variant.$1,
        scale: variant.$2,
      );
      final firstButton = find.widgetWithText(AccentButton, '打开 Wi‑Fi 设置');
      final secondButton = find.widgetWithText(AccentButton, '复制凭证');
      final firstRect = tester.getRect(firstButton);
      final secondRect = tester.getRect(secondButton);
      expect(firstRect.right, lessThanOrEqualTo(secondRect.left + 0.5));
      expect(firstRect.top, lessThan(secondRect.bottom));
      expect(secondRect.top, lessThan(firstRect.bottom));

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.tap(secondButton);
      await tester.pump();
      expect(copied, contains('WiFi-test'));
      expect(copied, contains('12345678'));
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  // ── Reduced motion ────────────────────────────────────────────────────

  testWidgets('reduce motion removes refresh spinners while keeping refresh callbacks', (
    tester,
  ) async {
    for (final disableAnimations in const [true, false]) {
      const path = '/tmp/1783919901_Alpha.wav';
      final local = _WalkController()
        ..exportedPaths = [path]
        ..refreshLocalGate = Completer<void>();
      addTearDown(local.dispose);
      await pumpFiles(
        tester,
        local,
        disableAnimations: disableAnimations,
      );
      final localRefresh = find.byKey(
        const ValueKey('local-recordings-refresh'),
      );
      await tester.drag(localRefresh, const Offset(0, 350));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(local.localRefreshCalls, 1);
      if (disableAnimations) {
        expect(find.byType(RefreshProgressIndicator), findsNothing);
        expect(
          find.byWidgetPredicate(
            (widget) => widget is CircularProgressIndicator,
          ),
          findsNothing,
        );
      } else {
        expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      }
      local.refreshLocalGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(RefreshProgressIndicator), findsNothing);
      await unmountToSettle(tester);

      final file = OfflineFileEntry(fileId: 1700000700, sizeBytes: 160);
      final device = _WalkController()
        ..connected = true
        ..files = [file]
        ..refreshDeviceGate = Completer<void>();
      addTearDown(device.dispose);
      await pumpFiles(
        tester,
        device,
        disableAnimations: disableAnimations,
      );
      await openDeviceTab(tester, 1);
      final deviceRefresh = find.byKey(
        const ValueKey('device-recordings-refresh'),
      );
      await tester.drag(deviceRefresh, const Offset(0, 350));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(device.deviceRefreshCalls, 1);
      if (disableAnimations) {
        expect(find.byType(RefreshProgressIndicator), findsNothing);
        expect(
          find.byWidgetPredicate(
            (widget) => widget is CircularProgressIndicator,
          ),
          findsNothing,
        );
      } else {
        expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      }
      device.refreshDeviceGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(RefreshProgressIndicator), findsNothing);
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('reduce motion hides indeterminate banner and join progress but keeps determinate values', (
    tester,
  ) async {
    for (final disableAnimations in const [true, false]) {
      final banner = _WalkController()
        ..exportProgress = ExportProgress(
          phase: ExportPhase.connectingWs,
          message: '正在连接设备热点…',
          totalFiles: 2,
        );
      addTearDown(banner.dispose);
      await pumpFiles(
        tester,
        banner,
        disableAnimations: disableAnimations,
      );
      expect(find.byKey(const ValueKey('files-export-banner')), findsOneWidget);
      expect(find.text('正在连接设备热点…'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
      if (disableAnimations) {
        expect(
          find.byType(LinearProgressIndicator),
          findsNothing,
          reason: 'indeterminate progress is hidden in reduce motion',
        );
      } else {
        final bar = find.byType(LinearProgressIndicator);
        expect(bar, findsOneWidget);
        expect(tester.widget<LinearProgressIndicator>(bar).value, isNull);
      }
      banner.exportProgress = ExportProgress(
        phase: ExportPhase.transferring,
        message: '正在传输…',
        totalFiles: 2,
        currentFileIndex: 1,
        bytesExpected: 200,
        bytesReceived: 100,
      );
      banner.notifyListeners();
      await tester.pump();
      final bannerDeterminate = find.byType(LinearProgressIndicator);
      expect(bannerDeterminate, findsOneWidget);
      expect(
        tester.widget<LinearProgressIndicator>(bannerDeterminate).value,
        closeTo(0.75, 0.001),
      );
      expect(find.text('正在传输…'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);

      final join = _JoinWalkController();
      addTearDown(join.dispose);
      await openWifiSheet(
        tester,
        join,
        disableAnimations: disableAnimations,
      );
      join.exportProgress = join.exportProgress.copyWith(
        phase: ExportPhase.connectingWs,
        message: '正在连接设备热点…',
      );
      join.notifyListeners();
      await tester.pump();
      final sheet = find.byType(BottomSheet);
      expect(sheet, findsOneWidget);
      expect(
        find.descendant(of: sheet, matching: find.text('正在导出…')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('取消导出')),
        findsOneWidget,
      );
      if (disableAnimations) {
        expect(
          find.descendant(
            of: sheet,
            matching: find.byType(LinearProgressIndicator),
          ),
          findsNothing,
        );
      } else {
        final bar = find.descendant(
          of: sheet,
          matching: find.byType(LinearProgressIndicator),
        );
        expect(bar, findsOneWidget);
        expect(tester.widget<LinearProgressIndicator>(bar).value, isNull);
      }
      join.exportProgress = join.exportProgress.copyWith(
        phase: ExportPhase.transferring,
        message: '正在传输…',
        totalFiles: 2,
        currentFileIndex: 1,
        bytesExpected: 200,
        bytesReceived: 100,
      );
      join.notifyListeners();
      await tester.pump();
      final joinDeterminate = find.descendant(
        of: sheet,
        matching: find.byType(LinearProgressIndicator),
      );
      expect(joinDeterminate, findsOneWidget);
      expect(
        tester.widget<LinearProgressIndicator>(joinDeterminate).value,
        closeTo(0.75, 0.001),
      );
      expect(
        find.descendant(of: sheet, matching: find.text('导出中…')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('取消导出')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('reduce motion hides indeterminate batch strip while keeping determinate progress', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000800, sizeBytes: 160);
    for (final disableAnimations in const [true, false]) {
      final c = _WalkController()
        ..connected = true
        ..files = [file]
        ..selecting = true;
      c.selectedFileIds.add(file.fileId);
      c.batchProgressValue = const BatchProgress(
        kind: BatchProgressKind.bleDownload,
        index: 0,
        total: 0,
        label: '等待文件大小',
        canCancel: true,
      );
      c.batchActiveValue = true;
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        disableAnimations: disableAnimations,
      );
      await tester.tap(find.text('设备端 (1)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      final strip = find.byKey(const ValueKey('device-download-progress'));
      expect(strip, findsOneWidget);
      expect(
        find.descendant(
          of: strip,
          matching: find.text('正在下载 0/0… 等待文件大小'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: strip,
          matching: find.byKey(const ValueKey('device-download-stop')),
        ),
        findsOneWidget,
      );
      if (disableAnimations) {
        expect(
          find.descendant(
            of: strip,
            matching: find.byType(LinearProgressIndicator),
          ),
          findsNothing,
        );
      } else {
        final bar = find.descendant(
          of: strip,
          matching: find.byType(LinearProgressIndicator),
        );
        expect(bar, findsOneWidget);
        expect(tester.widget<LinearProgressIndicator>(bar).value, isNull);
      }
      c.batchProgressValue = const BatchProgress(
        kind: BatchProgressKind.bleDownload,
        index: 1,
        total: 2,
        label: '录音一',
        canCancel: true,
      );
      c.notifyListeners();
      await tester.pump();
      final determinate = find.descendant(
        of: strip,
        matching: find.byType(LinearProgressIndicator),
      );
      expect(determinate, findsOneWidget);
      expect(
        tester.widget<LinearProgressIndicator>(determinate).value,
        closeTo(0.5, 0.001),
      );
      expect(
        find.descendant(of: strip, matching: find.text('正在下载 1/2… 录音一')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('reduce motion replaces selection toolbar delete spinner with a static icon', (
    tester,
  ) async {
    const path = '/tmp/1783920001_Alpha.wav';
    for (final disableAnimations in const [true, false]) {
      final c = _WalkController()
        ..exportedPaths = [path]
        ..localDeleteGate = Completer<void>();
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        disableAnimations: disableAnimations,
      );
      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      await tester.tap(row(path));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('删除所选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(c.localDeletes, hasLength(1));

      final toolbar = find.byKey(const ValueKey('recording-selection-toolbar'));
      expect(toolbar, findsOneWidget);
      final deleteButton = find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == '删除中…',
      );
      expect(deleteButton, findsOneWidget);
      expect(
        tester.getSize(deleteButton),
        const Size.square(AppLayout.selectionBarHeight),
      );
      if (disableAnimations) {
        expect(
          find.descendant(
            of: toolbar,
            matching: find.byType(CircularProgressIndicator),
          ),
          findsNothing,
        );
        expect(
          find.descendant(of: deleteButton, matching: find.byType(Icon)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: deleteButton,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is SizedBox &&
                  widget.width == 20 &&
                  widget.height == 20,
            ),
          ),
          findsOneWidget,
        );
      } else {
        expect(
          find.descendant(
            of: toolbar,
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );
      }
      c.localDeleteGate!.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });

  testWidgets('reduce motion replaces the active export step spinner with a static icon', (
    tester,
  ) async {
    for (final disableAnimations in const [true, false]) {
      final gate = Completer<bool>();
      final c = _JoinWalkController()..awaitGate = gate;
      addTearDown(c.dispose);
      await openWifiSheet(
        tester,
        c,
        disableAnimations: disableAnimations,
      );
      final sheet = find.byType(BottomSheet);
      expect(sheet, findsOneWidget);
      final title = find.descendant(
        of: sheet,
        matching: find.text('正在检测热点…'),
      );
      expect(title, findsOneWidget);
      if (disableAnimations) {
        expect(
          find.descendant(
            of: sheet,
            matching: find.byType(CircularProgressIndicator),
          ),
          findsNothing,
        );
        final stepRow = find
            .ancestor(of: title, matching: find.byType(Row))
            .first;
        expect(
          find.descendant(of: stepRow, matching: find.byType(Icon)),
          findsWidgets,
        );
      } else {
        expect(
          find.descendant(
            of: sheet,
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );
      }
      expect(tester.takeException(), isNull);
      gate.complete(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await unmountToSettle(tester);
    }
  });

  testWidgets('reduce motion replaces device row download and delete spinners with static icons', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000900, sizeBytes: 160);
    for (final disableAnimations in const [true, false]) {
      final downloading = _WalkController()
        ..connected = true
        ..files = [file];
      downloading.downloadingFileId = file.fileId;
      addTearDown(downloading.dispose);
      await pumpFiles(
        tester,
        downloading,
        disableAnimations: disableAnimations,
      );
      await tester.tap(find.text('设备端 (1)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      final rowFinder = deviceRow(file.fileId);
      expect(find.byTooltip('正在下载'), findsOneWidget);
      final downloadSpinner = find.descendant(
        of: rowFinder,
        matching: find.byType(CircularProgressIndicator),
      );
      if (disableAnimations) {
        expect(downloadSpinner, findsNothing);
        expect(
          find.descendant(
            of: rowFinder,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is SizedBox &&
                  widget.width == 20 &&
                  widget.height == 20,
            ),
          ),
          findsOneWidget,
        );
      } else {
        expect(downloadSpinner, findsOneWidget);
      }
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);

      final deleting = _WalkController()
        ..connected = true
        ..files = [file];
      deleting.deletingDeviceFileIds.add(file.fileId);
      addTearDown(deleting.dispose);
      await pumpFiles(
        tester,
        deleting,
        disableAnimations: disableAnimations,
      );
      await tester.tap(find.text('设备端 (1)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      final deletingRow = deviceRow(file.fileId);
      expect(find.byTooltip('正在删除'), findsOneWidget);
      expect(find.byTooltip('在设备上删除'), findsNothing);
      final deleteSpinner = find.descendant(
        of: deletingRow,
        matching: find.byType(CircularProgressIndicator),
      );
      if (disableAnimations) {
        expect(deleteSpinner, findsNothing);
        expect(
          find.descendant(
            of: deletingRow,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is SizedBox &&
                  widget.width == 20 &&
                  widget.height == 20,
            ),
          ),
          findsOneWidget,
        );
      } else {
        expect(deleteSpinner, findsOneWidget);
      }
      expect(tester.takeException(), isNull);
      await unmountToSettle(tester);
    }
  });
}

class _WalkController extends RecorderController {
  _WalkController() : super(loadPersistedState: false);

  final played = <String>[];
  final playFileIds = <int?>[];
  final shareCalls = <List<String>>[];
  final localDeletes = <List<String>>[];
  final renameCalls = <List<({String path, String label})>>[];
  final deviceDeletes = <List<int>>[];
  final lockedLocalPaths = <String>{};
  final lockedDeviceIds = <int>{};

  Completer<List<String>>? shareGate;
  Object? shareError;
  Completer<void>? localDeleteGate;
  Completer<void>? refreshLocalGate;
  Completer<void>? refreshDeviceGate;
  BatchRenameOutcome? renameOutcome;
  bool unknownTakeFlag = false;
  bool autoTransferFlag = false;
  BatchProgress? batchProgressValue;
  bool batchActiveValue = false;
  int localRefreshCalls = 0;
  int deviceRefreshCalls = 0;
  int downloadCalls = 0;

  @override
  bool get deviceTakeMayBeOpen => unknownTakeFlag;

  @override
  bool get autoTransferActive => autoTransferFlag;

  @override
  BatchProgress? get batchProgress => batchProgressValue;

  @override
  bool get bleBatchDownloadActive => batchActiveValue;

  @override
  bool canDeleteDeviceFile(int fileId) {
    if (lockedDeviceIds.contains(fileId)) return false;
    return super.canDeleteDeviceFile(fileId);
  }

  @override
  RecordingViewData recordingView(RecordingReference ref) {
    final base = super.recordingView(ref);
    final lockedLocal =
        ref.path != null && lockedLocalPaths.contains(ref.path);
    final lockedDevice =
        ref.fileId != null && lockedDeviceIds.contains(ref.fileId);
    if (!lockedLocal && !lockedDevice) return base;
    return RecordingViewData(
      reference: base.reference,
      path: base.path,
      title: base.title,
      text: base.text,
      live: base.live,
      paused: base.paused,
      audioLocked: true,
      finalizing: base.finalizing,
    );
  }

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    played.add(path);
    playFileIds.add(fileId);
    if (playingPath == path) {
      isPlaying = !isPlaying;
    } else {
      playingPath = path;
      isPlaying = true;
      position = Duration.zero;
      duration = const Duration(minutes: 1);
    }
    notifyListeners();
  }

  @override
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) {
    final selected = paths.toList(growable: false);
    shareCalls.add(selected);
    final gate = shareGate;
    if (gate != null) return gate.future;
    final error = shareError;
    if (error != null) return Future.error(error);
    return Future.value(selected);
  }

  @override
  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final selected = paths.toList(growable: false);
    localDeletes.add(selected);
    final gate = localDeleteGate;
    if (gate != null) await gate.future;
    exportedPaths = exportedPaths
        .where((path) => !selected.contains(path))
        .toList();
    notifyListeners();
    return (deleted: selected.length, failed: const <String>[]);
  }

  @override
  Future<BatchRenameOutcome> renameLocalExports(
    List<({String path, String label})> items, {
    void Function(int done, int total)? onProgress,
  }) async {
    renameCalls.add(List<({String path, String label})>.of(items));
    onProgress?.call(1, items.length);
    final outcome = renameOutcome;
    if (outcome != null) return outcome;
    return BatchRenameOutcome(
      renamed: 0,
      unchanged: 0,
      failed: [
        for (final item in items)
          BatchRenameFailure(
            path: item.path,
            label: item.label,
            reason: '无法重命名',
          ),
      ],
      newPaths: const [],
    );
  }

  @override
  Future<DeviceDeleteBatchOutcome> deleteDeviceFilesConfirmed(
    Iterable<int> fileIds,
  ) async {
    final ids = fileIds.toList(growable: false);
    deviceDeletes.add(ids);
    final results = [
      for (final id in ids) DeviceDeleteOutcome(fileId: id, deleted: true),
    ];
    selectedFileIds.removeAll(ids);
    selecting = selectedFileIds.isNotEmpty;
    notifyListeners();
    return DeviceDeleteBatchOutcome(
      deleted: ids.length,
      failed: const [],
      results: results,
    );
  }

  @override
  Future<void> refreshLocalFiles() async {
    localRefreshCalls++;
    final gate = refreshLocalGate;
    if (gate != null) return gate.future;
  }

  @override
  Future<void> refreshDeviceFiles() async {
    deviceRefreshCalls++;
    final gate = refreshDeviceGate;
    if (gate != null) return gate.future;
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}
}

class _DeviceHeaderController extends _WalkController {
  _DeviceHeaderController({required int count}) {
    connected = true;
    bridgeHealth = const BridgeHealth.starting();
    files = [
      for (var i = 0; i < count; i++)
        OfflineFileEntry(fileId: 1700000000 + i * 100, sizeBytes: 160),
    ];
  }
}

class _RichHeaderController extends _WalkController {
  _RichHeaderController() {
    connected = true;
    phase = AppPhase.busy;
    unknownTakeFlag = true;
    bridgeHealth = const BridgeHealth.starting();
    files = [
      OfflineFileEntry(fileId: 1700000100, sizeBytes: 160),
      OfflineFileEntry(fileId: 1700000200, sizeBytes: 160),
    ];
    selecting = true;
    selectedFileIds.addAll(files.map((file) => file.fileId));
  }

  @override
  List<OfflineFileEntry> get unexportedFiles => List.of(files);
}

class _JoinWalkController extends _WalkController {
  _JoinWalkController() {
    connected = true;
    files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
  }

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  Completer<bool>? awaitGate;
  bool awaitResult = false;
  bool rejectAll = false;

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: '请连接 Wi-Fi「${endpoint.ssid}」，然后点「继续导出」',
      ssid: endpoint.ssid,
      password: endpoint.password,
      endpoint: endpoint,
    );
    notifyListeners();
    return endpoint;
  }

  @override
  Future<bool> isOnSoftApNetwork() async => false;

  @override
  Future<bool> awaitSoftApNetwork() async {
    final gate = awaitGate;
    if (gate != null) return gate.future;
    return awaitResult;
  }

  @override
  Future<List<String>> continueWifiExport() async {
    if (rejectAll) {
      wifiExportVerified = true;
      wifiExportSavedPaths = const [];
      wifiExportRejectedPaths = const ['1700000000.opus.bin'];
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出完成但没有完整文件',
        savedPaths: const [],
        error: '没有可用的导出文件，请重试',
      );
      notifyListeners();
      return const [];
    }
    wifiExportVerified = true;
    wifiExportSavedPaths = const ['/tmp/1700000000.wav'];
    wifiExportRejectedPaths = const [];
    exportProgress = exportProgress.copyWith(
      phase: ExportPhase.done,
      message: '已导出 1 个完整文件',
      savedPaths: wifiExportSavedPaths,
      clearError: true,
    );
    notifyListeners();
    return wifiExportSavedPaths;
  }

  @override
  Future<void> cancelWifiExport() async {}
}
