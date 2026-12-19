// Workflow: library row accessibility + secondary-click menus.
//
// Covers the device-row real Checkbox, its single row semantics node, the
// local/device row context menus (items, disabled states, action execution,
// anchor placement, selection invariance), the single-row rename failure copy,
// and a 320-wide / 2.0x layout guard.

import 'dart:async';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));
  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));
  Finder selectToggle(String tab) => find.byKey(ValueKey('$tab-select-toggle'));

  Finder deviceCheckbox(int id) =>
      find.byKey(ValueKey('device-select-checkbox-$id'));

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
    Future<void> Function(String path)? revealInFinder,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(body: FilesBody(revealInFinder: revealInFinder)),
        ),
      ),
    );
    await tester.pump();
  }

  /// macOS right-click (Control-click uses the same secondary gesture).
  Future<void> openRowMenu(WidgetTester tester, Finder target) async {
    await tester.tap(target, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
  }

  /// Secondary-clicks the centre of [target] and returns the global anchor
  /// position the menu should be placed at.
  Future<Offset> openRowMenuAt(WidgetTester tester, Finder target) async {
    final position = tester.getCenter(target);
    await tester.tapAt(position, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    return position;
  }

  /// The popup's Material card (the visible menu surface), not the app's
  /// canvas Material above it.
  Finder menuSurface(Finder item) => find.ancestor(
    of: item,
    matching: find.byWidgetPredicate(
      (widget) => widget is Material && widget.type == MaterialType.card,
    ),
  );

  /// Opens this row's rename dialog, submits [label] and waits for the
  /// controller write to settle.
  Future<void> submitRowRename(
    WidgetTester tester,
    String path,
    String label,
  ) async {
    await openRowMenu(tester, row(path));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-rename')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(ValueKey('local-row-rename-input-$path')),
      label,
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
  }

  /// Drives real file IO from the controller while the fake-async test clock
  /// is held still: each round lets pending real IO complete, then flushes the
  /// continuations that were queued back on the test zone.
  Future<void> pumpRealIo(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> closeRowMenu(WidgetTester tester) async {
    // Tap the modal barrier above the list.
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
  }

  bool menuEnabled(WidgetTester tester, String key) =>
      tester.widget<PopupMenuItem<dynamic>>(find.byKey(ValueKey(key))).enabled;

  Finder iconButton(String tooltip) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == tooltip,
  );

  testWidgets('device rows use a real checkbox and expose row semantics', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();

    // §8.3: the device row must not use a bare check_circle icon.
    final checkboxFinder = deviceCheckbox(file.fileId);
    expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
    expect(
      find.descendant(
        of: deviceRow(file.fileId),
        matching: find.byType(Checkbox),
      ),
      findsOneWidget,
    );
    final initial = tester.widget<Checkbox>(checkboxFinder);
    expect(initial.value, isFalse);
    expect(initial.onChanged, isNotNull);

    // One click on the checkbox toggles exactly once; a nested InkWell firing
    // too would leave the row unselected again.
    await tester.tap(checkboxFinder);
    await tester.pumpAndSettle();
    expect(c.selectedFileIds, {file.fileId});
    expect(tester.widget<Checkbox>(checkboxFinder).value, isTrue);

    final data = tester
        .getSemantics(
          find.byKey(ValueKey('device-row-semantics-${file.fileId}')),
        )
        .getSemanticsData();
    expect(data.label, '${file.title}，${file.sizeLabel}');
    expect(data.flagsCollection.isSelected, Tristate.isTrue);
    expect(data.flagsCollection.isButton, isTrue);

    // The row Semantics node is the single owner of the row label. The text
    // column is wrapped in ExcludeSemantics, so the title/size are not exposed
    // as separate nodes and screen readers do not announce the row twice.
    expect(find.bySemanticsLabel(data.label), findsOneWidget);
    expect(find.bySemanticsLabel(file.title), findsNothing);
    final excluded = find.ancestor(
      of: find.text(file.title),
      matching: find.byType(ExcludeSemantics),
    );
    expect(excluded, findsOneWidget);
    expect(
      find.descendant(of: excluded, matching: find.text(file.sizeLabel)),
      findsOneWidget,
    );

    await tester.tap(checkboxFinder);
    await tester.pumpAndSettle();
    expect(c.selectedFileIds, isEmpty);
    expect(tester.widget<Checkbox>(checkboxFinder).value, isFalse);

    // A locked row keeps the checkbox visible but disabled, matching the row
    // tap and long-press gates.
    final lockedFile = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final locked = _LockableDeviceController({lockedFile.fileId})
      ..connected = true
      ..files = [lockedFile]
      ..selecting = true;
    locked.selectedFileIds.add(lockedFile.fileId);
    addTearDown(locked.dispose);
    await pumpFiles(tester, locked);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    final lockedCheckbox = tester.widget<Checkbox>(
      deviceCheckbox(lockedFile.fileId),
    );
    expect(lockedCheckbox.value, isTrue);
    expect(lockedCheckbox.onChanged, isNull);
    expect(
      tester
          .widget<InkWell>(
            find.byKey(ValueKey('device-recording-row-${lockedFile.fileId}')),
          )
          .onTap,
      isNull,
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('local row menu shows row actions and honors audio locks', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _LockableLocalController(const {})..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    expect(find.byKey(ValueKey('local-row-menu-$path-select')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(ValueKey('local-row-menu-$path-select')),
        matching: find.text('选择'),
      ),
      findsOneWidget,
    );
    expect(find.text('播放'), findsOneWidget);
    expect(find.text('重命名…'), findsOneWidget);
    expect(find.text('在 Finder 中显示'), findsOneWidget);
    expect(find.text('分享…'), findsOneWidget);
    expect(find.text('删除…'), findsOneWidget);
    expect(menuEnabled(tester, 'local-row-menu-$path-select'), isTrue);
    expect(menuEnabled(tester, 'local-row-menu-$path-play'), isTrue);
    expect(menuEnabled(tester, 'local-row-menu-$path-rename'), isTrue);
    expect(menuEnabled(tester, 'local-row-menu-$path-reveal'), isTrue);
    expect(menuEnabled(tester, 'local-row-menu-$path-share'), isTrue);
    expect(menuEnabled(tester, 'local-row-menu-$path-delete'), isTrue);

    // A single-row delete keeps the same destructive contract as the batch
    // path but names one file: no selection is active here, so「所选的 N 个」
    // would be wrong. Cancel keeps the row.
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-delete')));
    await tester.pumpAndSettle();
    expect(find.text('删除这个本地录音？'), findsOneWidget);
    expect(
      find.text(
        '将永久删除这个本地录音，以及对应的文字稿/说话人姓名/翻译；'
        '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('所选的'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(row(path), findsOneWidget);

    final locked = _LockableLocalController({path})..exportedPaths = [path];
    addTearDown(locked.dispose);
    await pumpFiles(tester, locked);
    await openRowMenu(tester, row(path));

    expect(menuEnabled(tester, 'local-row-menu-$path-select'), isFalse);
    expect(menuEnabled(tester, 'local-row-menu-$path-play'), isFalse);
    expect(menuEnabled(tester, 'local-row-menu-$path-rename'), isFalse);
    expect(menuEnabled(tester, 'local-row-menu-$path-share'), isFalse);
    expect(menuEnabled(tester, 'local-row-menu-$path-delete'), isFalse);
    // Non-mutating entries stay available.
    expect(menuEnabled(tester, 'local-row-menu-$path-reveal'), isTrue);
    await closeRowMenu(tester);
  });

  testWidgets('an encrypted .opus.bin row disables play and explains why', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Raw.opus.bin';
    final c = _ActionSpyController()..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    // The row itself must not offer a duration or pretend the bytes play.
    expect(find.byKey(ValueKey('recording-row-$path')), findsOneWidget);
    expect(
      find.descendant(of: row(path), matching: find.text('--:-- · 加密未解密，不可播放')),
      findsOneWidget,
    );

    await openRowMenu(tester, row(path));
    expect(menuEnabled(tester, 'local-row-menu-$path-play'), isFalse);
    expect(
      find.descendant(
        of: find.byKey(ValueKey('local-row-menu-$path-play')),
        matching: find.text('加密未解密，不可播放'),
      ),
      findsOneWidget,
    );
    // Playing must be impossible from the menu, not only from the row status.
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-play')));
    await tester.pumpAndSettle();
    expect(c.played, isEmpty);
    // The block is specific to playback: rename/delete stay available so the
    // encrypted artifact can still be cleaned up.
    expect(menuEnabled(tester, 'local-row-menu-$path-rename'), isTrue);
    expect(menuEnabled(tester, 'local-row-menu-$path-delete'), isTrue);
    await closeRowMenu(tester);
  });

  testWidgets('local menu select enters selection and play calls playback', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _ActionSpyController()..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-play')));
    await tester.pumpAndSettle();
    expect(c.played, [path]);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );

    await openRowMenu(tester, row(path));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-select')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.descendant(of: row(path), matching: find.byType(Checkbox)),
          )
          .value,
      isTrue,
    );
  });

  testWidgets('local row menu 选择 replaces an existing selection', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    bool checked(String path) => tester
        .widget<Checkbox>(
          find.descendant(of: row(path), matching: find.byType(Checkbox)),
        )
        .value!;

    await openRowMenu(tester, row(alpha));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$alpha-select')));
    await tester.pumpAndSettle();

    // The device tab's selectOnly clears first; the local menu must match it
    // instead of appending to the previous selection.
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checked(alpha), isTrue);
    expect(checked(beta), isFalse);
  });

  testWidgets(
    'single-row rename locks toolbar and row menu until the write finishes',
    (tester) async {
      const alpha = '/tmp/1783917051_Alpha.wav';
      const beta = '/tmp/1783917052_Beta.wav';
      final c = _DelayedRenameController()..exportedPaths = [alpha, beta];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      await tester.tap(row(alpha));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);

      await openRowMenu(tester, row(alpha));
      await tester.tap(find.byKey(ValueKey('local-row-menu-$alpha-rename')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(ValueKey('local-row-rename-input-$alpha')),
        'Renamed',
      );
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      expect(c.renameStarted.isCompleted, isTrue);
      expect(c.requestedLabel, 'Renamed');

      // The dialog is gone, but the controller write is still pending: every
      // local mutation entry stays locked.
      expect(tester.widget<IconButton>(iconButton('保存所选')).onPressed, isNull);
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('local-rename-selected')),
            )
            .onPressed,
        isNull,
      );
      expect(tester.widget<IconButton>(iconButton('删除所选')).onPressed, isNull);

      await openRowMenu(tester, row(beta));
      expect(menuEnabled(tester, 'local-row-menu-$beta-rename'), isFalse);
      expect(menuEnabled(tester, 'local-row-menu-$beta-share'), isFalse);
      expect(menuEnabled(tester, 'local-row-menu-$beta-delete'), isFalse);
      // Selection and playback are non-mutating and stay available.
      expect(menuEnabled(tester, 'local-row-menu-$beta-select'), isTrue);
      expect(menuEnabled(tester, 'local-row-menu-$beta-play'), isTrue);
      await closeRowMenu(tester);

      c.renameRelease.complete(alpha);
      await tester.pumpAndSettle();
      expect(
        tester.widget<IconButton>(iconButton('保存所选')).onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('local-rename-selected')),
            )
            .onPressed,
        isNotNull,
      );
      expect(
        tester.widget<IconButton>(iconButton('删除所选')).onPressed,
        isNotNull,
      );
    },
  );

  testWidgets('device row menu shows download/delete and a disabled rename', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    await openRowMenu(tester, deviceRow(file.fileId));
    expect(
      find.byKey(ValueKey('device-row-menu-${file.fileId}')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(ValueKey('device-row-menu-${file.fileId}-select')),
        matching: find.text('选择'),
      ),
      findsOneWidget,
    );
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('删除…'), findsOneWidget);
    expect(find.text('重命名'), findsOneWidget);
    expect(find.text('设备端名称由录音 ID 生成，暂不支持重命名'), findsOneWidget);
    expect(
      menuEnabled(tester, 'device-row-menu-${file.fileId}-select'),
      isTrue,
    );
    expect(menuEnabled(tester, 'device-row-menu-${file.fileId}'), isTrue);
    expect(
      menuEnabled(tester, 'device-row-menu-${file.fileId}-delete'),
      isTrue,
    );
    expect(
      menuEnabled(tester, 'device-row-menu-${file.fileId}-rename'),
      isFalse,
    );

    // 「选择」 enters the controller-owned selection with exactly this row.
    await tester.tap(
      find.byKey(ValueKey('device-row-menu-${file.fileId}-select')),
    );
    await tester.pumpAndSettle();
    expect(c.selecting, isTrue);
    expect(c.selectedFileIds, {file.fileId});

    // Busy closes the BLE pull and delete paths, and the row Checkbox itself
    // becomes non-interactive (not just the menu entries).
    c.phase = AppPhase.busy;
    c.notifyListeners();
    await tester.pump();
    final busyCheckbox = tester.widget<Checkbox>(deviceCheckbox(file.fileId));
    expect(busyCheckbox.value, isTrue);
    expect(busyCheckbox.onChanged, isNull);
    expect(
      tester
          .widget<InkWell>(
            find.byKey(ValueKey('device-recording-row-${file.fileId}')),
          )
          .onTap,
      isNull,
    );
    await openRowMenu(tester, deviceRow(file.fileId));
    expect(
      menuEnabled(tester, 'device-row-menu-${file.fileId}-select'),
      isFalse,
    );
    expect(menuEnabled(tester, 'device-row-menu-${file.fileId}'), isFalse);
    expect(
      menuEnabled(tester, 'device-row-menu-${file.fileId}-delete'),
      isFalse,
    );
    expect(
      menuEnabled(tester, 'device-row-menu-${file.fileId}-rename'),
      isFalse,
    );
    await closeRowMenu(tester);

    // An audio-locked / paused-take row closes both actions as well.
    final lockedFile = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final locked = _LockableDeviceController({lockedFile.fileId})
      ..connected = true
      ..files = [lockedFile];
    addTearDown(locked.dispose);
    await pumpFiles(tester, locked);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await openRowMenu(tester, deviceRow(lockedFile.fileId));
    expect(
      menuEnabled(tester, 'device-row-menu-${lockedFile.fileId}-select'),
      isFalse,
    );
    expect(
      menuEnabled(tester, 'device-row-menu-${lockedFile.fileId}'),
      isFalse,
    );
    expect(
      menuEnabled(tester, 'device-row-menu-${lockedFile.fileId}-delete'),
      isFalse,
    );
    await closeRowMenu(tester);
  });

  testWidgets('device row download menu calls the controller', (tester) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _DeviceActionSpyController()
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    await openRowMenu(tester, deviceRow(file.fileId));
    expect(menuEnabled(tester, 'device-row-menu-${file.fileId}'), isTrue);
    await tester.tap(find.byKey(ValueKey('device-row-menu-${file.fileId}')));
    await tester.pumpAndSettle();

    expect(c.downloadedFileIds, [file.fileId]);
  });

  testWidgets('device row delete menu confirms before deleting', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _DeviceActionSpyController()
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    // Cancel: the confirmation is shown and the controller is untouched.
    await openRowMenu(tester, deviceRow(file.fileId));
    await tester.tap(
      find.byKey(ValueKey('device-row-menu-${file.fileId}-delete')),
    );
    await tester.pumpAndSettle();
    expect(find.text('删除这个设备端录音？'), findsOneWidget);
    expect(find.textContaining('尚未保存到本地'), findsOneWidget);
    expect(c.deletedFileIds, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.deletedFileIds, isEmpty);
    expect(deviceRow(file.fileId), findsOneWidget);

    // Confirm: exactly this row is handed to the controller.
    await openRowMenu(tester, deviceRow(file.fileId));
    await tester.tap(
      find.byKey(ValueKey('device-row-menu-${file.fileId}-delete')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(c.deletedFileIds, [file.fileId]);
    expect(find.text('已删除设备端录音'), findsOneWidget);
  });

  testWidgets('local row share menu calls prepareLocalSharePaths', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _LocalActionSpyController()..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-share')));
    await tester.pumpAndSettle();

    expect(c.shareRequests, [
      [path],
    ]);
  });

  testWidgets(
    'local menu anchors at the secondary click and reveal uses seam',
    (tester) async {
      const path = '/tmp/1783917051_Alpha.wav';
      final c = RecorderController(loadPersistedState: false)
        ..exportedPaths = [path];
      addTearDown(c.dispose);
      final revealed = <String>[];
      await pumpFiles(
        tester,
        c,
        revealInFinder: (path) async => revealed.add(path),
      );

      final anchor = await openRowMenuAt(tester, row(path));
      final item = find.byKey(ValueKey('local-row-menu-$path-select'));
      final surface = menuSurface(item);
      expect(surface, findsOneWidget);
      final menuRect = tester.getRect(surface);
      expect(
        menuRect.contains(anchor),
        isTrue,
        reason: 'menu $menuRect must cover the secondary-click anchor $anchor',
      );

      await tester.tap(find.byKey(ValueKey('local-row-menu-$path-reveal')));
      await tester.pumpAndSettle();
      expect(revealed, [path]);
    },
  );

  testWidgets('single-row rename shows the same-name conflict reason', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync(
      'ui1_rename_conflict_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final source = File(p.join(directory.path, '1783917051_Alpha.wav'))
      ..writeAsStringSync('source-bytes');
    final existing = File(p.join(directory.path, '1783917051_Beta.wav'))
      ..writeAsStringSync('target-bytes');
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [source.path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    // The real controller performs the no-replace check against the real
    // filesystem; the UI must show its reason instead of the generic copy.
    await submitRowRename(tester, source.path, 'Beta');
    await pumpRealIo(tester);

    expect(find.text('同名文件已存在'), findsOneWidget);
    expect(find.text('无法重命名，请检查名称后重试'), findsNothing);
    expect(source.readAsStringSync(), 'source-bytes');
    expect(existing.readAsStringSync(), 'target-bytes');
    expect(c.exportedPaths, [source.path]);
  });

  testWidgets('single-row rename shows the missing-source reason', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync(
      'ui1_rename_missing_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final source = File(p.join(directory.path, '1783917051_Alpha.wav'))
      ..writeAsStringSync('source-bytes');
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [source.path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(source.path));
    await tester.tap(
      find.byKey(ValueKey('local-row-menu-${source.path}-rename')),
    );
    await tester.pumpAndSettle();
    // The row is still in the catalog while the dialog is open; only the file
    // behind it disappears before submit.
    source.deleteSync();
    await tester.enterText(
      find.byKey(ValueKey('local-row-rename-input-${source.path}')),
      'Beta',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await pumpRealIo(tester);

    expect(find.text('文件不存在'), findsOneWidget);
    expect(find.text('无法重命名，请检查名称后重试'), findsNothing);
  });

  testWidgets('single-row rename shows the active-take reason verbatim', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    // `renameLocalExport` maps the core reason `录音正在使用` to this
    // single-rename copy (recorder_controller.dart); a take can become locked
    // between opening the menu and submitting the dialog.
    final c = _RenameErrorController(StateError('录音保存后再试'))
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await submitRowRename(tester, path, 'Beta');

    expect(c.renameRequests, [(path, 'Beta')]);
    expect(find.text('录音保存后再试'), findsOneWidget);
    expect(find.text('无法重命名，请检查名称后重试'), findsNothing);
  });

  testWidgets('single-row rename keeps the generic copy for unknown errors', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _RenameErrorController(Exception('disk full'))
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await submitRowRename(tester, path, 'Beta');

    expect(find.text('无法重命名，请检查名称后重试'), findsOneWidget);
  });

  testWidgets('opening a row menu never changes selection', (tester) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [alpha, beta]
      ..files = [first, second];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    // Idle local row: secondary click must not open the detail route.
    await openRowMenu(tester, row(alpha));
    expect(find.byTooltip('更多操作'), findsNothing);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    await closeRowMenu(tester);

    // Selecting mode: the checked row and the count stay untouched when the
    // menu opens over another row.
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    await openRowMenu(tester, row(beta));
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(
      tester
          .widget<Checkbox>(
            find.descendant(of: row(alpha), matching: find.byType(Checkbox)),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<Checkbox>(
            find.descendant(of: row(beta), matching: find.byType(Checkbox)),
          )
          .value,
      isFalse,
    );
    await closeRowMenu(tester);
    expect(find.text('已选 1 项'), findsOneWidget);

    // Device tab selection is owned by the controller and is equally inert.
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
    c
      ..selecting = true
      ..selectedFileIds.add(first.fileId)
      ..notifyListeners();
    await tester.pump();

    await openRowMenu(tester, deviceRow(second.fileId));
    expect(c.selectedFileIds, {first.fileId});
    expect(c.selecting, isTrue);
    await closeRowMenu(tester);
    expect(c.selectedFileIds, {first.fileId});
    expect(c.selecting, isTrue);
  });

  testWidgets('rows and menus fit a 320 wide list at 2.0x', (tester) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [path]
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2.0);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Non-selection state: the action band is always painted now, so both
    // 48 pt targets must fit at 320 wide / 2.0x without an overflow.
    expect(
      find.descendant(
        of: deviceRow(file.fileId),
        matching: iconButton('通过蓝牙下载'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: deviceRow(file.fileId),
        matching: iconButton('在设备上删除'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(deviceCheckbox(file.fileId), findsOneWidget);
    expect(tester.takeException(), isNull);

    // The menus themselves must fit too (the device rename hint is the widest
    // localised text in this flow).
    await openRowMenu(tester, deviceRow(file.fileId));
    expect(tester.takeException(), isNull);
    await closeRowMenu(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local row menu offers 转写 when ASR is configured', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Transcribe.wav';
    final c = _TranscribeController(asrConfiguredFlag: true)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    expect(
      find.byKey(ValueKey('local-row-menu-$path-transcribe')),
      findsOneWidget,
    );
    expect(menuEnabled(tester, 'local-row-menu-$path-transcribe'), isTrue);
    expect(
      find.descendant(
        of: find.byKey(ValueKey('local-row-menu-$path-transcribe')),
        matching: find.text('转写'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-transcribe')));
    await tester.pumpAndSettle();
    expect(c.transcribeCalls, [path]);
    expect(c.cancelCalls, 0);
  });

  testWidgets('transcribe stays disabled for .opus.bin and locked rows', (
    tester,
  ) async {
    const raw = '/tmp/1783917051_Raw.opus.bin';
    final rawController = _TranscribeController(asrConfiguredFlag: true)
      ..exportedPaths = [raw];
    addTearDown(rawController.dispose);
    await pumpFiles(tester, rawController);

    await openRowMenu(tester, row(raw));
    expect(
      find.byKey(ValueKey('local-row-menu-$raw-transcribe')),
      findsOneWidget,
    );
    expect(menuEnabled(tester, 'local-row-menu-$raw-transcribe'), isFalse);
    expect(
      find.descendant(
        of: find.byKey(ValueKey('local-row-menu-$raw-transcribe')),
        matching: find.text('加密未解密，无法转写'),
      ),
      findsOneWidget,
    );
    await closeRowMenu(tester);
    expect(rawController.transcribeCalls, isEmpty);

    // A take that is still being written must not be uploaded either.
    const path = '/tmp/1783917052_Locked.wav';
    final locked = _LockableLocalController({path})
      ..asrConfiguredFlag = true
      ..exportedPaths = [path];
    addTearDown(locked.dispose);
    await pumpFiles(tester, locked);

    await openRowMenu(tester, row(path));
    expect(
      find.byKey(ValueKey('local-row-menu-$path-transcribe')),
      findsOneWidget,
    );
    expect(menuEnabled(tester, 'local-row-menu-$path-transcribe'), isFalse);
    await closeRowMenu(tester);
  });

  testWidgets('a running job replaces the entry with 取消转写', (tester) async {
    const path = '/tmp/1783917053_Running.wav';
    final c = _TranscribeController(asrConfiguredFlag: true)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    c.transcription.value = LocalTranscriptionProgress(
      fileId: 1783917053,
      path: path,
      fraction: 0.5,
      uploadedChunks: 2,
    );
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    expect(
      find.byKey(ValueKey('local-row-menu-$path-transcribe')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey('local-row-menu-$path-cancel-transcribe')),
      findsOneWidget,
    );
    expect(
      menuEnabled(tester, 'local-row-menu-$path-cancel-transcribe'),
      isTrue,
    );

    await tester.tap(
      find.byKey(ValueKey('local-row-menu-$path-cancel-transcribe')),
    );
    await tester.pumpAndSettle();
    expect(c.cancelCalls, 1);
    expect(c.transcribeCalls, isEmpty);
  });

  testWidgets('the row shows 转写中 42%', (tester) async {
    const path = '/tmp/1783917054_Progress.wav';
    final c = _TranscribeController(asrConfiguredFlag: true)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    c.transcriptsByPath[path] = '文字稿';
    await pumpFiles(tester, c);

    // Baseline: an idle transcript row says so without any progress widget.
    expect(find.text('--:-- · 有文字稿'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);

    c.transcription.value = LocalTranscriptionProgress(
      fileId: 1783917054,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
    );
    await tester.pump();

    expect(find.text('转写中 42%'), findsOneWidget);
    expect(find.text('--:-- · 有文字稿'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('overwrite confirmation cancels without transcribing', (
    tester,
  ) async {
    const path = '/tmp/1783917055_Overwrite.wav';
    final c = _TranscribeController(asrConfiguredFlag: true)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    c.transcriptsByPath[path] = '旧文字稿';
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    expect(find.text('重新转写'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-transcribe')));
    await tester.pumpAndSettle();

    expect(find.text('重新转写？'), findsOneWidget);
    expect(find.textContaining('覆盖现有文字稿'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('transcribe-cancel')));
    await tester.pumpAndSettle();
    expect(c.transcribeCalls, isEmpty);
  });

  testWidgets('no 转写 entry when ASR is not configured', (tester) async {
    const path = '/tmp/1783917056_Unconfigured.wav';
    final c = _TranscribeController()..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    expect(
      find.byKey(ValueKey('local-row-menu-$path-transcribe')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey('local-row-menu-$path-cancel-transcribe')),
      findsNothing,
    );
    expect(find.textContaining('转写'), findsNothing);
    await closeRowMenu(tester);
  });
}

/// Audio-locked local row, like a take that is still being written.
class _LockableLocalController extends RecorderController {
  _LockableLocalController(this.lockedPaths) : super(loadPersistedState: false);

  final Set<String> lockedPaths;

  /// 默认未配置 ASR，现有用例的菜单项集合保持不变。
  bool asrConfiguredFlag = false;

  @override
  bool get asrConfigured => asrConfiguredFlag;

  @override
  RecordingViewData recordingView(RecordingReference ref) => RecordingViewData(
    reference: ref,
    title: 'Recording',
    text: '',
    path: ref.path,
    audioLocked: ref.path != null && lockedPaths.contains(ref.path),
  );
}

/// Device rows whose take is unresolved/audio-locked must close download,
/// delete and selection toggles.
class _LockableDeviceController extends RecorderController {
  _LockableDeviceController(this.lockedIds) : super(loadPersistedState: false);

  final Set<int> lockedIds;

  @override
  RecordingViewData recordingView(RecordingReference ref) => RecordingViewData(
    reference: ref,
    title: 'Recording',
    text: '',
    path: ref.path,
    audioLocked: ref.fileId != null && lockedIds.contains(ref.fileId),
  );

  @override
  bool canDeleteDeviceFile(int fileId) => !lockedIds.contains(fileId);
}

class _ActionSpyController extends RecorderController {
  _ActionSpyController() : super(loadPersistedState: false);

  final List<String> played = [];

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    played.add(path);
  }
}

class _DelayedRenameController extends RecorderController {
  _DelayedRenameController() : super(loadPersistedState: false);

  final Completer<void> renameStarted = Completer<void>();
  final Completer<String> renameRelease = Completer<String>();
  String? requestedPath;
  String? requestedLabel;

  @override
  Future<String> renameLocalExport(String path, String label) {
    requestedPath = path;
    requestedLabel = label;
    if (!renameStarted.isCompleted) renameStarted.complete();
    return renameRelease.future;
  }
}

/// Records the controller calls made by the device-row menu actions.
class _DeviceActionSpyController extends RecorderController {
  _DeviceActionSpyController() : super(loadPersistedState: false);

  final List<int> downloadedFileIds = [];
  final List<int> deletedFileIds = [];

  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadedFileIds.add(file.fileId);
  }

  @override
  Future<DeviceDeleteOutcome> deleteDeviceFileConfirmed(int fileId) async {
    deletedFileIds.add(fileId);
    return DeviceDeleteOutcome(fileId: fileId, deleted: true);
  }
}

/// Records the local-row share request without touching the platform sheet.
class _LocalActionSpyController extends RecorderController {
  _LocalActionSpyController() : super(loadPersistedState: false);

  final List<List<String>> shareRequests = [];

  @override
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) async {
    final request = paths.toList(growable: false);
    shareRequests.add(request);
    return request;
  }
}

/// Fails the single-row rename with [error] after recording the request.
class _RenameErrorController extends RecorderController {
  _RenameErrorController(this.error) : super(loadPersistedState: false);

  final Object error;
  final List<(String, String)> renameRequests = [];

  @override
  Future<String> renameLocalExport(String path, String label) async {
    renameRequests.add((path, label));
    throw error;
  }
}

/// Serves the local-transcription entry without touching the network.
class _TranscribeController extends RecorderController {
  _TranscribeController({this.asrConfiguredFlag = false})
    : super(loadPersistedState: false);

  bool asrConfiguredFlag;

  @override
  bool get asrConfigured => asrConfiguredFlag;

  final transcribeCalls = <String>[];
  int cancelCalls = 0;

  @override
  Future<LocalTranscriptionOutcome> transcribeLocalExport(String path) async {
    transcribeCalls.add(path);
    return LocalTranscriptionOutcome.done('已转写文字稿');
  }

  @override
  void cancelLocalTranscription() {
    cancelCalls++;
  }

  final transcription = ValueNotifier<LocalTranscriptionProgress?>(null);

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  @override
  void dispose() {
    transcription.dispose();
    super.dispose();
  }
}
